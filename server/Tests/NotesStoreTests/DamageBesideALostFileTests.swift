import Dispatch
import Foundation
import Logging
import OneSQLite
import OneSQLiteTesting
import ServerTestSupport
import Testing

@testable import NotesStore

/// What a look finds of a database after a call has met its cut log.
private enum FoundBesides {
  case fileLost(String)
  case lookFailed

  /// What is wrong with `said`, nil where it says the damage first and then this. The words are asked, and not the values, as a
  /// person goes by them.
  func isMissing(in said: String) -> Comment? {
    let besides =
      switch self {
      case .fileLost(let path): "nothing is at `\(path)` any more"
      case .lookFailed: "whether the database's files are lost could not be seen: "
      }
    let code = Damage.logCut.rawValue
    if said.hasPrefix("SQLite failed (\(code)): "), said.contains(besides) { return nil }
    return "it said \"\(said)\", wanted the damage (\(code)) first and then \"\(besides)\""
  }
}

/// Cuts the log of the database in `folder`, has a read of `watched` meet that and catch the error, and puts the log's bytes back.
private func aReadMeetsTheCutLog(in folder: URL, of watched: WatchedDatabase) async throws {
  let log = folder.appendingPathComponent("notes.db-wal")
  let sound = try Data(contentsOf: log)
  try writeInPlace(Data(), over: log)
  // SQLite can refuse the end of a read whose body caught the error
  _ = try? await watched.read { tx in _ = try? tx.rows("SELECT blob FROM keyring") }
  try writeInPlace(sound, over: log)
}

/// What `watched` answers to a look, a write and its close, by the name of each, and the status that the server ends with after that
/// close, nil where it closed.
private func whatIsSaid(by watched: WatchedDatabase) async -> (
  words: [(of: String, words: String)], endsWith: Int32?
) {
  let looked = await watched.trouble().map { "\($0)" } ?? "nothing"
  let written: String
  do {
    try await watched.write { _, _ in
      _ = Issue.record(
        "write(_:) ran its body after a call had met damage, wanted it refused before")
    }
    written = "nothing, as the write was confirmed"
  } catch { written = "\(error)" }
  let closed: String
  let endsWith: Int32?
  do throws(StoreError) {
    try await watched.close(after: nil, log: silentLog)
    closed = "nothing, as the database was closed"
    endsWith = nil
  } catch {
    closed = "\(error)"
    endsWith = exitStatus(of: error)
  }
  return ([("trouble()", looked), ("write(_:)", written), ("close(after:)", closed)], endsWith)
}

@Test(arguments: [false, true])
func damageMetWhileAFileIsLostIsSaidFirstAndTheLostFileBesides(theDamageIsMetFirst: Bool)
  async throws
{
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
        case 2:
          // Nobody looks between the two
          if theDamageIsMetFirst { try await aReadMeetsTheCutLog(in: folder, of: watched) }
          try FileManager.default.moveItem(atPath: path, toPath: away)
        case 4 where !theDamageIsMetFirst:
          try await aReadMeetsTheCutLog(in: folder, of: watched)
        default: break
        }
      } catch {
        Issue.record(
          error,
          "the damage or the move of the file at look \(looks) of watch(log:look:) threw this, wanted no error"
        )
      }
      if looks == 6 { throw CancellationError() }
    }
    var said = lines.take()
    let start = "watch the database's files: "
    try #require(said.count == (theDamageIsMetFirst ? 1 : 2), "\(said)")
    if !theDamageIsMetFirst {
      #expect(said.removeFirst().hasPrefix("\(start)nothing is at `\(path)` any more, "))
    }
    try #require(said[0].hasPrefix(start), "\(said)")
    let both = FoundBesides.fileLost(path)
    let missing = both.isMissing(in: String(said[0].dropFirst(start.count)))
    #expect(missing == nil, "the watch: \(missing ?? "")")

    let left = try files(in: folder)
    let answers = await whatIsSaid(by: watched)
    #expect(answers.endsWith == 90)
    for (of, words) in answers.words {
      let missing = both.isMissing(in: words)
      #expect(missing == nil, "\(of): \(missing ?? "")")
    }
    #expect(try files(in: folder) == left)
    await made.database.closeGivingUpLostFiles()
  }
}

@Test func damageIsSaidFirstWhereTheLookForLostFilesFails() async throws {
  try await withTemporaryFolder { folder in
    let made = try await DatabaseToDamage(in: folder)
    let watched = WatchedDatabase(made.database)
    try await aReadMeetsTheCutLog(in: folder, of: watched)
    try await refusingTheLookForLostFiles(on: made.database) {
      let answers = await whatIsSaid(by: watched)
      #expect(answers.endsWith == 90)
      for (of, words) in answers.words {
        let missing = FoundBesides.lookFailed.isMissing(in: words)
        #expect(missing == nil, "\(of): \(missing ?? "")")
      }
    }
    await made.database.closeGivingUpLostFiles()
  }
}

/// The write is called while nothing is known, meets the damage itself and catches the error, so that its look inside the
/// transaction is the first thing that could tell of it, and fails.
@Test func aWriteThatMetDamageIsToldItWhereItsOwnLookFails() async throws {
  try await withTemporaryFolder { folder in
    let made = try await DatabaseToDamage(in: folder)
    let watched = WatchedDatabase(made.database)
    try made.putTheOldPageOfTheIndex()
    try await refusingTheLookForLostFiles(on: made.database) {
      do {
        try await watched.write { tx, _ in try? takeTheNoteOutOfTheIndex(tx) }
        Issue.record(
          "the write whose look failed after it met damage was confirmed, wanted StoreError.notWritten"
        )
      } catch StoreError.notWritten(.damaged(.failed(let failure), .failed(let reason))) {
        #expect(failure.extendedCode == Damage.oldPageOfAnIndex.rawValue)
        #expect(reason.hasPrefix("SQLite failed (1802): "), "\(reason)")
      } catch {
        Issue.record(
          "the write whose look failed after it met damage ended in \(error), wanted StoreError.notWritten with the damage and the failed look"
        )
      }
    }
    await made.database.closeGivingUpLostFiles()
  }
}

/// The close is called while nothing is known, and waits for a read that meets the cut log once the file is moved away. OneSQLite
/// takes no call from the moment that its close waits, by which the test knows that it is asked nothing before any more.
@Test(.timeLimit(.minutes(1)))
func aCloseThatIsTheFirstToMeetDamageAndALostFileSaysBoth() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let away = folder.appendingPathComponent("away.db").path
    let log = folder.appendingPathComponent("notes.db-wal")
    let made = try await DatabaseToDamage(in: folder)
    let watched = WatchedDatabase(made.database)
    let sound = try Data(contentsOf: log)
    let (turns, turn) = AsyncStream.makeStream(of: Void.self)
    let readGoesOn = DispatchSemaphore(value: 0)
    let read = Task {
      try await watched.read { tx in
        turn.finish()
        readGoesOn.wait()
        _ = try? tx.rows("SELECT blob FROM keyring")
      }
    }
    for await _ in turns {}
    let closing = Task { try await watched.close(after: nil, log: silentLog) }
    var takesCalls = true
    while takesCalls {
      do { try await made.database.read { _ in } } catch SQLiteError.closed { takesCalls = false }
    }
    let damaged = Result {
      try writeInPlace(Data(), over: log)
      try FileManager.default.moveItem(atPath: path, toPath: away)
    }
    readGoesOn.signal()
    _ = await read.result
    let closed = await closing.result
    try damaged.get()
    try writeInPlace(sound, over: log)

    if case .failure(let error) = closed {
      let missing = FoundBesides.fileLost(path).isMissing(in: "\(error)")
      #expect(missing == nil, "close(after: nil): \(missing ?? "")")
    } else {
      Issue.record(
        "close(after: nil) closed a database that had lost its file and met a cut log, wanted StoreError.leftOpen"
      )
    }
    await made.database.closeGivingUpLostFiles()
  }
}
