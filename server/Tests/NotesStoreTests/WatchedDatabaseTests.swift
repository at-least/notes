import Foundation
import Logging
import OneSQLite
import OneSQLiteTesting
import ServerTestSupport
import Testing

@testable import NotesStore

/// What a run over a database can have come to by its end, and who has met it by then.
enum MetByTheEnd: CaseIterable {
  case nothing
  /// Nobody has looked since: the close is the first to meet it.
  case lostSinceTheLastLook
  /// The same, and the file is at its path again right after the close.
  case lostSinceTheLastLookAndBackAfterTheClose
  case lost
  case lostAndBack
  /// By a read of the server's own.
  case damaged
  /// By a call whose error the server was not told.
  case damagedAndNotTold
  case notToBeSeen

  /// Whether `trouble` is what the end is to say.
  func isSaid(by trouble: DatabaseTrouble) -> Bool {
    switch (self, trouble) {
    case (.lostSinceTheLastLook, .lost), (.lostSinceTheLastLookAndBackAfterTheClose, .lost),
      (.lost, .lost), (.lostAndBack, .wasLost), (.damaged, .damaged),
      (.damagedAndNotTold, .damaged), (.notToBeSeen, .notKnown):
      true
    default: false
    }
  }
}

/// OneSQLite's close refuses what it finds by its own look, and knows of no loss that is over. A database that nobody holds any
/// more closes itself by another look, on threads of its own: measured 2026-12-28 for OneSQLite 0.31.2, that copied the log into
/// the file after 14 of 30 closes that were refused for a file which was back by then, and after 25 of 30 whose look had failed.
/// So whether the database is held is what is asked here, beside the files: `watched` is all that holds it.
@Test(arguments: MetByTheEnd.allCases)
func whereThereIsTroubleTheEndChangesNothingAtThePathAndSaysItWithTheErrorOfTheRun(
  met: MetByTheEnd
) async throws {
  struct Thrown: Error {}
  try await withTemporaryFolder { folder in
    let file = folder.appendingPathComponent("notes.db")
    let away = folder.appendingPathComponent("away.db")
    try await makeNewDatabase(at: file.path, log: silentLog)
    let sound = try Data(contentsOf: file)
    func openAndClose() async throws -> (isHeld: () -> Bool, left: [String: Data]) {
      let database = try SQLiteDatabase(path: file.path, file: .mustExist)
      let watched = WatchedDatabase(database)
      try await watched.write { tx in
        _ = try tx.execute("INSERT INTO keyring (id, version, blob) VALUES (1, 1, x'01')")
      }
      switch met {
      case .nothing, .notToBeSeen: break
      case .lostSinceTheLastLook, .lostSinceTheLastLookAndBackAfterTheClose:
        try FileManager.default.moveItem(at: file, to: away)
      case .lost, .lostAndBack:
        try FileManager.default.moveItem(at: file, to: away)
        #expect(await watched.trouble() != nil)
        if met == .lostAndBack { try FileManager.default.moveItem(at: away, to: file) }
      case .damaged, .damagedAndNotTold:
        try writeInPlace(Data("x".utf8), over: file)
        let read: @Sendable (SQLiteReadTx) throws -> Int64 = { tx in
          try tx.oneValue("SELECT count(*) FROM notes")
        }
        await #expect(throws: SQLiteError.self) {
          if met == .damaged {
            _ = try await watched.read(read)
          } else {
            _ = try await database.read(read)
          }
        }
        try writeInPlace(sound, over: file)
      }
      var left = try files(in: folder)
      do {
        if met == .notToBeSeen {
          try await refusingTheLookForLostFiles(on: database) {
            try await watched.close(after: Thrown())
          }
        } else {
          try await watched.close(after: Thrown())
        }
        #expect(met == .nothing, "it was closed")
      } catch StoreError.leftOpen(let trouble, let failure) {
        #expect(met.isSaid(by: trouble), "\(trouble)")
        #expect(failure == "Thrown()")
        #expect(exitStatus(of: StoreError.leftOpen(trouble, runEndedIn: failure)) == 90)
        #expect(try files(in: folder) == left)
      }
      if met == .lostSinceTheLastLookAndBackAfterTheClose {
        try FileManager.default.moveItem(at: away, to: file)
        left["notes.db"] = left.removeValue(forKey: "away.db")
      }
      return ({ [weak database] in database != nil }, left)
    }
    let (isHeld, left) = try await openAndClose()
    #expect(isHeld() == (met != .nothing))
    if met == .nothing {
      #expect(Array(try files(in: folder).keys) == ["notes.db"])
    } else {
      #expect(try files(in: folder) == left)
    }
  }
}

/// Writes `bytes` into `file` in its place, as `cp` does.
private func writeInPlace(_ bytes: Data, over file: URL) throws {
  let handle = try FileHandle(forWritingTo: file)
  try handle.truncate(atOffset: 0)
  try handle.write(contentsOf: bytes)
  try handle.close()
}

/// The run over a database can end by a cancellation, and its end is to say what is so of the files: a sound database is closed,
/// and a lost one is told as lost, not as one that could not be looked at.
@Test(arguments: [false, true])
func aCancelledCallerIsToldAtTheCloseWhatIsSo(isLost: Bool) async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let watched = WatchedDatabase(try SQLiteDatabase(path: path, file: .mustExist))
    if isLost { try FileManager.default.removeItem(atPath: path) }
    let closing = Task { () -> (any Error)? in
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      do {
        try await watched.close(after: nil)
        return nil
      } catch {
        return error
      }
    }
    let ended = await closing.value
    guard isLost else {
      #expect(ended == nil)
      return
    }
    guard case .leftOpen(.lost(let files), runEndedIn: nil)? = ended as? StoreError else {
      Issue.record("it ended in \(String(describing: ended))")
      return
    }
    #expect(files.map(\.loss) == [.missing])
  }
}

/// Whoever cannot look does not know that all is well. The next look that goes through says what is so.
@Test func aLookThatFailsIsTroubleUntilOneGoesThrough() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let database = try SQLiteDatabase(path: path, file: .mustExist)
    let watched = WatchedDatabase(database)
    #expect(await watched.trouble() == nil)
    try await refusingTheLookForLostFiles(on: database) {
      guard case .notKnown? = await watched.trouble() else {
        Issue.record("a look that failed was taken for one that found all well")
        return
      }
      do {
        try await watched.write { _ in }
        Issue.record("a write was confirmed that could not look")
      } catch SQLiteError.failed(let failure) {
        #expect(failure.step == .lostFiles)
      }
    }
    #expect(await watched.trouble() == nil)
    try await watched.close(after: nil)
  }
}

@Test func whatTheWatchFindsIsOneLineOfTheLogHoweverManyLooksFindIt() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let away = folder.appendingPathComponent("away.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let database = try SQLiteDatabase(path: path, file: .mustExist)
    let watched = WatchedDatabase(database)
    let lines = KeptLines()
    var looks = 0
    await watched.watch(log: lines.logger(from: .error)) {
      looks += 1
      switch looks {
      case 3: try FileManager.default.moveItem(atPath: path, toPath: away)
      case 6: try FileManager.default.moveItem(atPath: away, toPath: path)
      case 9: throw CancellationError()
      default: break
      }
    }
    let said = lines.take()
    let lost = "nothing is at `\(path)` any more, "
    try #require(said.count == 2, "\(said)")
    #expect(said[0].hasPrefix("watch the database's files: \(lost)"), "\(said)")
    #expect(
      said[1].hasPrefix(
        "watch the database's files: an earlier look at the database's files said: \(lost)"),
      "\(said)")
    await database.closeGivingUpLostFiles()
  }
}

/// The trouble is met while the write has its turn, long after it was called, and is over again before its last look: the body
/// waits until the test has seen another file at the path and put the own one back.
@Test func aWriteThatWasCalledBeforeTheTroubleWasMetIsRefusedToo() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let away = folder.appendingPathComponent("away.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let database = try SQLiteDatabase(path: path, file: .mustExist)
    let watched = WatchedDatabase(database)
    let (turns, turn) = AsyncStream.makeStream(of: Void.self)
    let seen = DispatchSemaphore(value: 0)
    async let written: Void = watched.write { _ in
      turn.finish()
      seen.wait()
    }
    for await _ in turns {}
    try FileManager.default.moveItem(atPath: path, toPath: away)
    try FileManager.default.copyItem(atPath: away, toPath: path)
    let met = await watched.trouble()
    try FileManager.default.removeItem(atPath: path)
    try FileManager.default.moveItem(atPath: away, toPath: path)
    seen.signal()
    #expect(met != nil)
    do {
      try await written
      Issue.record("it was confirmed")
    } catch StoreError.notWritten(.wasLost(let files)) {
      #expect(files.map(\.loss) == [.replaced])
    }
    // One that is let go of closes itself later, while its folder is removed
    await database.closeGivingUpLostFiles()
  }
}

/// The words of OneSQLite in a sentence of the server's name the steps, so the server's own beside them do not again.
@Test func whatIsSaidOfTroubleHasTheStepsByOneSQLitesWordsAlone() throws {
  let steps = "https://github.com/at-least/one-sqlite#"
  let lost = SQLiteLostFile(path: "/d/notes.db", loss: .missing)
  func error(_ code: Int32, _ call: SQLiteFailingCall) throws -> SQLiteError {
    try errorOfACall(call, extendedCode: code, onDatabaseAt: "/d/notes.db")
  }
  // Every code that is taken for damage, at each call of the server that can meet it; a close names three of them alone
  let calls: [SQLiteFailingCall] = [.statement("SELECT 1"), .beginRead, .beginWrite, .commit]
  let met = try [11, 26, 267, 522, 779].flatMap { (code: Int32) in
    try calls.map { DatabaseTrouble.damaged(try error(code, $0)) }
  }
  let metBefore = try [11, 26, 522].map { (code: Int32) in
    DatabaseTrouble.damaged(try error(code, .close))
  }
  // A look fails by a disk error alone
  let notKnown = try [10, 1802].map { (code: Int32) in
    DatabaseTrouble.notKnown("\(try error(code, .lostFiles))")
  }
  for trouble in [.lost([lost]), .wasLost([lost])] + met + metBefore + notKnown {
    let words = "\(trouble)"
    #expect(words.contains(lost.addressOfTheSteps), "\(words)")
    for said in [
      StoreError.notWritten(trouble), .notToBeEnded(trouble), .leftOpen(trouble, runEndedIn: nil),
    ] {
      let said = "\(said)"
      #expect(said.hasPrefix(words), "\(said)")
      #expect(!said.dropFirst(words.count).contains(steps), "\(said)")
      #expect(
        said.hasSuffix(" and move nothing, before the steps linked above are taken"), "\(said)")
    }
  }
}

/// What the unit's `RestartPreventExitStatus=` goes by. Where a start again could cost rows it is 90, and where it is refused
/// again until somebody has mended the disk or a right it is 1: the server is back then by itself.
@Test func theStatusOfAnErrorOfTheDatabaseIsByWhetherAStartAgainCanCostRows() throws {
  let path = "/d/notes.db"
  func call(_ code: Int32) throws -> SQLiteError {
    try errorOfACall(.beginRead, extendedCode: code, onDatabaseAt: path)
  }
  func open(_ code: Int32) throws -> SQLiteError {
    try errorOfAnOpen(extendedCode: code, ofDatabaseAt: path)
  }
  let lost = SQLiteLostFile(path: path, loss: .missing)
  for error in [
    // A page that the disk does not give, a damaged file, no database, a log that was cut
    try call(266), try call(11), try call(26), try call(522), try open(11), try open(26),
    try open(522),
    try errorOfAnOpen(whoseFilesChanged: .fileIsGone, besides: 5, ofDatabaseAt: path),
    .filesAreLost([lost], log: path + "-wal"), .noFile(path: path, log: nil),
    .emptyFile(path: path, log: path + "-wal"),
    .logWithoutDatabase(path: path, log: path + "-wal"),
  ] {
    #expect(exitStatus(of: error) == 90, "\(error)")
  }
  for error in [
    // A lock, a full disk, a right that lacks, a file that the system does not open
    try call(5), try call(13), try open(5), try open(13), try open(8), try open(14),
    .fileExists(path: path),
  ] {
    #expect(exitStatus(of: error) == 1, "\(error)")
  }
}
