import Dispatch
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
  case damaged
  case notToBeSeen

  /// Whether `trouble` is what the end is to say.
  func isSaid(by trouble: DatabaseTrouble) -> Bool {
    switch (self, trouble) {
    case (.lostSinceTheLastLook, .lost), (.lostSinceTheLastLookAndBackAfterTheClose, .lost),
      (.lost, .lost), (.lostAndBack, .wasLost), (.damaged, .damaged), (.notToBeSeen, .notKnown):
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
      try await watched.write { tx, _ in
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
      case .damaged:
        try writeInPlace(Data("x".utf8), over: file)
        await #expect(throws: SQLiteError.self) {
          _ = try await watched.read { tx -> Int64 in
            try tx.oneValue("SELECT count(*) FROM notes")
          }
        }
        try writeInPlace(sound, over: file)
      }
      var left = try files(in: folder)
      do {
        if met == .notToBeSeen {
          try await refusingTheLookForLostFiles(on: database) {
            try await watched.close(after: Thrown(), log: silentLog)
          }
        } else {
          try await watched.close(after: Thrown(), log: silentLog)
        }
        #expect(
          met == .nothing,
          "close(after:) closed the database after \(met), wanted StoreError.leftOpen")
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
func writeInPlace(_ bytes: Data, over file: URL) throws {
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
        try await watched.close(after: nil, log: silentLog)
        return nil
      } catch {
        return error
      }
    }
    let ended = await closing.value
    guard isLost else {
      #expect(ended == nil, "close(after: nil) of a sound database, wanted no error")
      return
    }
    guard case .leftOpen(.lost(let files), runEndedIn: nil)? = ended as? StoreError else {
      Issue.record(
        "close(after: nil), called by a cancelled task after the file was removed, ended in \(ended.map { "\($0)" } ?? "a close"), wanted StoreError.leftOpen with .lost"
      )
      return
    }
    #expect(files.map(\.loss) == [.missing])
  }
}

/// OneSQLite's close forgets a loss that is over by its look, and the write that met it is what remembers it. So the close is to
/// ask only once that write has ended: it is called while nothing is known, and the file is at its path again before the read
/// ends, for which OneSQLite's close waits before it looks. A close whose caller is cancelled waits for the write too.
@Test(arguments: [false, true])
func aLossThatAWriteMeetsWhileTheCloseWaitsForItLeavesTheDatabaseOpen(isCancelled: Bool)
  async throws
{
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let away = folder.appendingPathComponent("away.db").path
    let made = try await DatabaseToDamage(in: folder)
    let watched = WatchedDatabase(made.database)
    let left = try fileAndLog(in: folder)
    let (turns, turn) = AsyncStream.makeStream(of: Void.self)
    let (readGoesOn, writeGoesOn) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
    let read = Task {
      try await watched.read { _ in
        turn.yield()
        readGoesOn.wait()
      }
    }
    let write = Task {
      try await watched.write { _, _ in
        turn.yield()
        writeGoesOn.wait()
      }
    }
    var bodies = turns.makeAsyncIterator()
    for _ in 1...2 { await bodies.next() }
    // It runs up to its first wait before the next line does
    let closing = Task.immediate {
      if isCancelled { unsafe withUnsafeCurrentTask { unsafe $0?.cancel() } }
      try await watched.close(after: nil, log: silentLog)
    }
    let moved = Result { try FileManager.default.moveItem(atPath: path, toPath: away) }
    writeGoesOn.signal()
    let written = await write.result
    let movedBack = Result { try FileManager.default.moveItem(atPath: away, toPath: path) }
    readGoesOn.signal()
    try await read.value
    let closed = await closing.result
    try moved.get()
    try movedBack.get()

    if case .failure(StoreError.notWritten(.lost(let files))) = written {
      #expect(files.map(\.loss) == [.missing])
    } else {
      Issue.record(
        "the write whose file was moved away in its body ended in \(written), wanted StoreError.notWritten(.lost)"
      )
    }
    switch closed {
    // By whether the close looked before the file was back. One that is put back in the middle of the look is told as replaced, by
    // OneSQLite 0.31.2, so which file it was is all that is asked
    case .failure(StoreError.leftOpen(.lost(let files), runEndedIn: nil)),
      .failure(StoreError.leftOpen(.wasLost(let files), runEndedIn: nil)):
      #expect(files.map(\.path) == [path])
    default:
      Issue.record(
        "close(after: nil), called before a write met a lost file, ended in \(closed), wanted StoreError.leftOpen with .lost or .wasLost"
      )
    }
    let now = try fileAndLog(in: folder)
    for name in ["notes.db", "notes.db-wal"] {
      #expect(
        now[name] == left[name],
        "\(name) has \(now[name].map { "\($0.count) bytes" } ?? "no file") after the close, wanted the \(left[name]?.count ?? 0) from before byte for byte"
      )
    }
    await made.database.closeGivingUpLostFiles()
  }
}

/// The rows are in these two. The `-shm` file has none, and a read under way alone writes into it.
func fileAndLog(in folder: URL) throws -> [String: Data] {
  try files(in: folder).filter { ["notes.db", "notes.db-wal"].contains($0.key) }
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
      let found = await watched.trouble()
      guard case .notKnown? = found else {
        Issue.record(
          "trouble() gave \(String(describing: found)) for a look that failed, wanted .notKnown")
        return
      }
      do {
        try await watched.write { _, _ in }
        Issue.record(
          "write(_:) was confirmed though its look for lost files failed, wanted that look's SQLiteError"
        )
      } catch SQLiteError.failed(let failure) {
        #expect(failure.step == .lostFiles)
      }
    }
    #expect(await watched.trouble() == nil)
    try await watched.close(after: nil, log: silentLog)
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
    await watched.watch(log: lines.logger(from: .error)) { () async throws(CancellationError) in
      looks += 1
      do {
        switch looks {
        case 3: try FileManager.default.moveItem(atPath: path, toPath: away)
        case 6: try FileManager.default.moveItem(atPath: away, toPath: path)
        default: break
        }
      } catch {
        Issue.record(
          error,
          "the move of the file at look \(looks) of watch(log:look:) threw this, wanted no error")
      }
      if looks == 9 { throw CancellationError() }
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
    async let written: Void = watched.write { _, _ in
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
      Issue.record(
        "write(_:), called before another file was at the path, was confirmed after it, wanted StoreError.notWritten(.wasLost)"
      )
    } catch StoreError.notWritten(.wasLost(let files)) {
      #expect(files.map(\.loss) == [.replaced])
    }
    // One that is let go of closes itself later, while its folder is removed
    await database.closeGivingUpLostFiles()
  }
}

/// The words of OneSQLite in a sentence of the server's name the steps, so the server's own beside them do not again. This gives
/// each text for `trouble` that is not so, none where all are.
func saidWithTheStepsOtherThanOnce(of trouble: DatabaseTrouble) -> [String] {
  let steps = "https://github.com/at-least/one-sqlite#"
  let words = "\(trouble)"
  let sentences = [
    StoreError.notWritten(trouble), .notRead(trouble), .notToBeEnded(trouble),
    .leftOpen(trouble, runEndedIn: nil),
  ].map { "\($0)" }
  return (words.contains(steps + "watch-the-files-of-an-open-database") ? [] : [words])
    + sentences.filter { said in
      !said.hasPrefix(words) || said.dropFirst(words.count).contains(steps)
        || !said.hasSuffix(" and move nothing, before the steps linked above are taken")
    }
}

/// The words for damage that a call has met are asked where a file is damaged
/// (`onceACallHasMetADamagedFileNothingIsWrittenOrReadAndTheDatabaseStaysOpen`): without one no test can make that error.
@Test func whatIsSaidOfTroubleHasTheStepsByOneSQLitesWordsAlone() throws {
  let lost = SQLiteLostFile(path: "/d/notes.db", loss: .missing)
  func error(_ code: Int32, _ call: SQLiteFailingCall) throws -> SQLiteError {
    try errorOfACall(call, extendedCode: code, onDatabaseAt: "/d/notes.db")
  }
  let metBefore = try [11, 26, 522].map { (code: Int32) in
    DatabaseTrouble.damaged(try error(code, .close), .eachIsAtItsPath)
  }
  // A look fails by a disk error alone
  let notKnown = try [10, 1802].map { (code: Int32) in
    DatabaseTrouble.notKnown("\(try error(code, .lostFiles))")
  }
  let metBesides = try [
    LookAtTheFiles.lost([lost]), .failed("\(try error(1802, .lostFiles))"),
  ].map { DatabaseTrouble.damaged(try error(522, .close), $0) }
  let notAsLeft = [
    WrongAnswer.lowerKey(table: "notes", found: 1, noted: 2), .damagedPages(["a line"]),
    .checkEndedAtItsBound(["a line"]),
    .notAsked("a reason"),
  ].map(DatabaseTrouble.notAsLeft)
  for trouble in [.lost([lost]), .wasLost([lost])] + metBefore + notKnown + metBesides + notAsLeft {
    #expect(saidWithTheStepsOtherThanOnce(of: trouble) == [])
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
