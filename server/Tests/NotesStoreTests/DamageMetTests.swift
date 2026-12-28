import Dispatch
import Foundation
import Logging
import OneSQLite
import ServerTestSupport
import Testing

@testable import NotesStore

/// What is done to the files of an open database, by the code of SQLite's with which a call then meets it.
enum Damage: Int32, CaseIterable {
  /// The file is cut to its first page.
  case fileCut = 11
  /// A text is written over a file whose log is empty, so that a reader's next transaction takes its first page from it.
  case textOverTheFile = 26
  case logCut = 522
  /// One page of an index is again as it was before the last save. SQLite confirms a write that met this, caught the error and
  /// went on.
  case oldPageOfAnIndex = 779
}

private let pageSize = 4096

/// A database opened anew, with a note in its file and a keyring in its log alone, for a test that damages it.
struct DatabaseToDamage {
  let database: SQLiteDatabase
  private let file: URL
  private let log: URL
  /// The page of the index of the notes' `seq` from before the note was saved, and where it is in the file.
  private let oldPage: (at: Range<Int>, bytes: Data)

  /// `busyTimeout` is that of `database`: far longer than a test takes, but for one that has a write wait to its end.
  init(in folder: URL, busyTimeout: Duration = .seconds(10)) async throws {
    file = folder.appendingPathComponent("notes.db")
    log = folder.appendingPathComponent("notes.db-wal")
    try await makeNewDatabase(at: file.path, log: silentLog)
    let withNoNote = try Data(contentsOf: file)
    let first = try SQLiteDatabase(path: file.path, file: .mustExist)
    let page: Int = try await first.write { tx in
      try tx.execute(
        "INSERT INTO notes (id, save_number, versions, seq, deleted, blob, updated_at) VALUES ('a', 1, '{}', 1, 0, x'01', 1)"
      )
      return try tx.oneValue(
        "SELECT rootpage FROM sqlite_schema WHERE name = 'sqlite_autoindex_notes_2'")
    }
    await closeAndSeeItClosed(first)
    let at = (page - 1) * pageSize..<page * pageSize
    oldPage = (at, withNoNote.subdata(in: at))
    database = try SQLiteDatabase(
      path: file.path, file: .mustExist, busyTimeout: busyTimeout)
    try await database.write { tx in
      try tx.execute("INSERT INTO keyring (id, version, blob) VALUES (1, 1, x'01')")
    }
  }

  /// Damages the files, has `watched` make a call that meets it and catches the error, and puts the files' bytes back, so that
  /// the calls after it meet nothing by themselves.
  func isDamagedForACallThatTellsNobody(_ damage: Damage, of watched: WatchedDatabase) async throws
  {
    if damage == .textOverTheFile { try await database.emptyWriteAheadLog() }
    let sound = (file: try Data(contentsOf: file), log: try Data(contentsOf: log))
    switch damage {
    case .fileCut: try writeInPlace(sound.file.prefix(pageSize), over: file)
    case .textOverTheFile:
      try writeInPlace(Data(repeating: 0x78, count: sound.file.count), over: file)
    case .logCut: try writeInPlace(Data(), over: log)
    case .oldPageOfAnIndex: try putTheOldPageOfTheIndex()
    }
    if damage == .oldPageOfAnIndex {
      // The body itself returned: whether its write is confirmed is another test's
      _ = try? await watched.write { tx, _ in try? takeTheNoteOutOfTheIndex(tx) }
    } else {
      // SQLite can refuse the end of a read whose body caught the error, and with another code
      _ = try? await watched.read { tx in
        _ = try? tx.rows("SELECT blob FROM keyring")
        _ = try? tx.rows("SELECT blob FROM notes WHERE seq = 1")
      }
    }
    try writeInPlace(sound.file, over: file)
    try writeInPlace(sound.log, over: log)
  }

  func putTheOldPageOfTheIndex() throws {
    var bytes = try Data(contentsOf: file)
    bytes.replaceSubrange(oldPage.at, with: oldPage.bytes)
    try writeInPlace(bytes, over: file)
  }
}

/// It takes the note's number out of the index, where `Damage.oldPageOfAnIndex` lacks it.
func takeTheNoteOutOfTheIndex(_ tx: borrowing SQLiteWriteTx) throws {
  try tx.execute("UPDATE notes SET seq = 2 WHERE id = 'a'")
}

/// The code of SQLite's in `trouble`, nil where it is none of damage.
func code(ofDamageIn trouble: DatabaseTrouble?) -> Int32? {
  guard case .damaged(.failed(let failure), _)? = trouble else { return nil }
  return failure.extendedCode
}

/// The code of the damage for which a write or a read was refused, nil where it was confirmed or ended in another error.
private func codeOfTheRefusal(of call: () async throws -> Void) async -> Int32? {
  do {
    try await call()
    return nil
  } catch StoreError.notWritten(let trouble) {
    return code(ofDamageIn: trouble)
  } catch StoreError.notRead(let trouble) {
    return code(ofDamageIn: trouble)
  } catch { return nil }
}

/// The caller of the call that meets it is told nothing, and the files are sound again by the next call.
@Test(arguments: Damage.allCases)
func onceACallHasMetADamagedFileNothingIsWrittenOrReadAndTheDatabaseStaysOpen(damage: Damage)
  async throws
{
  try await withTemporaryFolder { folder in
    let made = try await DatabaseToDamage(in: folder)
    let watched = WatchedDatabase(made.database)
    #expect(await watched.trouble() == nil)
    try await made.isDamagedForACallThatTellsNobody(damage, of: watched)

    let refusal = await codeOfTheRefusal {
      try await watched.write { _, _ in
        _ = Issue.record(
          "write(_:) ran its body after a call had met \(damage), wanted it refused before")
      }
    }
    #expect(refusal == damage.rawValue)
    let refusalOfARead = await codeOfTheRefusal {
      try await watched.read { _ in
        _ = Issue.record(
          "read(_:) ran its body after a call had met \(damage), wanted it refused before")
      }
    }
    #expect(refusalOfARead == damage.rawValue)
    let trouble = await watched.trouble()
    #expect(code(ofDamageIn: trouble) == damage.rawValue)
    #expect(trouble.map(saidWithTheStepsOtherThanOnce) == [])

    let lines = KeptLines()
    var looks = 0
    await watched.watch(log: lines.logger(from: .error)) { () async throws(CancellationError) in
      looks += 1
      if looks == 4 { throw CancellationError() }
    }
    let said = lines.take()
    try #require(said.count == 1, "\(said)")
    #expect(
      said[0].hasPrefix("watch the database's files: SQLite failed (\(damage.rawValue)): "),
      "\(said)")

    let left = try files(in: folder)
    do {
      try await watched.close(after: nil, log: silentLog)
      Issue.record(
        "close(after: nil) closed the database after a call had met \(damage), wanted StoreError.leftOpen"
      )
    } catch StoreError.leftOpen(let trouble, let failure) {
      #expect(code(ofDamageIn: trouble) == damage.rawValue)
      #expect(exitStatus(of: StoreError.leftOpen(trouble, runEndedIn: failure)) == 90)
    }
    #expect(try files(in: folder) == left)
    await made.database.closeGivingUpLostFiles()
  }
}

/// The second write is called while the first has its turn, before the first meets the damage. `db.damageMet` tells of it before
/// the first write's body goes on, so before the second's begins.
@Test(arguments: [false, true])
func aWriteThatWaitsBehindTheOneThatMetTheDamageIsRefused(theErrorIsCaught: Bool) async throws {
  try await withTemporaryFolder { folder in
    let made = try await DatabaseToDamage(in: folder)
    let watched = WatchedDatabase(made.database)
    try made.putTheOldPageOfTheIndex()
    let (turns, turn) = AsyncStream.makeStream(of: Void.self)
    let called = DispatchSemaphore(value: 0)
    let first = Task {
      try await watched.write { tx, _ in
        turn.finish()
        called.wait()
        do {
          try takeTheNoteOutOfTheIndex(tx)
          Issue.record(
            "the first write took the note out of the damaged index with no error, wanted SQLite failed (779)"
          )
        } catch {
          #expect(made.database.damageMet != nil)
          if !theErrorIsCaught { throw error }
        }
      }
    }
    for await _ in turns {}
    // It runs up to where the call waits for its turn before the next line does
    let second = Task.immediate {
      try await watched.write { _, _ in
        _ = Issue.record(
          "the second write(_:) ran its body after the first had met damage, wanted it refused before"
        )
      }
    }
    called.signal()
    if theErrorIsCaught {
      #expect(await codeOfTheRefusal { try await first.value } == 779)
    } else {
      await #expect(throws: SQLiteError.self) { try await first.value }
    }
    #expect(await codeOfTheRefusal { try await second.value } == 779)
    await made.database.closeGivingUpLostFiles()
  }
}

@Test func aWriteUnderWayWhileAReadMeetsDamageIsRefused() async throws {
  try await withTemporaryFolder { folder in
    let made = try await DatabaseToDamage(in: folder)
    let watched = WatchedDatabase(made.database)
    let (turns, turn) = AsyncStream.makeStream(of: Void.self)
    let met = DispatchSemaphore(value: 0)
    let write = Task {
      try await watched.write { _, _ in
        turn.finish()
        met.wait()
      }
    }
    for await _ in turns {}
    let damaged = await Task {
      try await made.isDamagedForACallThatTellsNobody(.logCut, of: watched)
    }
    .result
    met.signal()
    try damaged.get()
    #expect(await codeOfTheRefusal { try await write.value } == 522)
    await made.database.closeGivingUpLostFiles()
  }
}

/// OneSQLite has four connections that read, and each is in a read here as the last read is called. One of them meets the damage
/// and catches the error, so that the last one gets its turn only after it.
@Test func aReadThatWaitsForItsTurnAsDamageIsMetIsRefused() async throws {
  try await withTemporaryFolder { folder in
    let made = try await DatabaseToDamage(in: folder)
    let watched = WatchedDatabase(made.database)
    let (turns, turn) = AsyncStream.makeStream(of: Void.self)
    let (oneMeetsIt, theOthersEnd) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
    let meets = Task {
      try await watched.read { tx in
        turn.yield()
        oneMeetsIt.wait()
        _ = try? tx.rows("SELECT blob FROM keyring")
      }
    }
    let others = (1...3).map { _ in
      Task {
        try await watched.read { _ in
          turn.yield()
          theOthersEnd.wait()
        }
      }
    }
    var bodies = turns.makeAsyncIterator()
    for _ in 1...4 { await bodies.next() }
    // It runs up to where the call waits for its turn before the next line does
    let last = Task.immediate {
      try await watched.read { _ in
        _ = Issue.record(
          "the read that waited ran its body after damage was met, wanted it refused")
      }
    }
    let damaged = Result {
      try writeInPlace(Data(), over: folder.appendingPathComponent("notes.db-wal"))
    }
    oneMeetsIt.signal()
    _ = await meets.result
    let refusal = await codeOfTheRefusal { try await last.value }
    for _ in others { theOthersEnd.signal() }
    for other in others { _ = await other.result }
    try damaged.get()
    #expect(refusal == Damage.logCut.rawValue)
    await made.database.closeGivingUpLostFiles()
  }
}

/// Each is told once. From then on the damage is what is said, as nobody has said it yet: the loss was a line of the log.
@Test func damageMetAfterALossThatIsOverIsToldToo() async throws {
  try await withTemporaryFolder { folder in
    let made = try await DatabaseToDamage(in: folder)
    let watched = WatchedDatabase(made.database)
    let path = folder.appendingPathComponent("notes.db").path
    let away = folder.appendingPathComponent("away.db").path
    let lines = KeptLines()
    var looks = 0
    await watched.watch(log: lines.logger(from: .error)) { () async throws(CancellationError) in
      looks += 1
      do {
        switch looks {
        case 2: try FileManager.default.moveItem(atPath: path, toPath: away)
        case 4: try FileManager.default.moveItem(atPath: away, toPath: path)
        case 6: try await made.isDamagedForACallThatTellsNobody(.logCut, of: watched)
        default: break
        }
      } catch {
        Issue.record(
          error,
          "the damage or the move of the file at look \(looks) of watch(log:look:) threw this, wanted no error"
        )
      }
      if looks == 8 { throw CancellationError() }
    }
    let said = lines.take()
    try #require(said.count == 3, "\(said)")
    let start = "watch the database's files: "
    #expect(said[0].hasPrefix(start + "nothing is at `\(path)` any more, "), "\(said)")
    #expect(said[1].hasPrefix(start + "an earlier look at the database's files said: "), "\(said)")
    #expect(said[2].hasPrefix(start + "SQLite failed (522): "), "\(said)")
    await made.database.closeGivingUpLostFiles()
  }
}
