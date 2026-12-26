import Foundation
import Logging
import OneSQLite
import ServerTestSupport
import Testing

@testable import NotesStore

/// A `SQLiteDatabase` that nobody holds any more closes itself, on a thread of its own: a program that ends right after may be
/// gone before that or not, so its end does not show it. `watched` is all that holds the database here.
@Test(arguments: [false, true])
func aDatabaseThatIsNotToBeClosedIsNotLetGoOfEither(isLost: Bool) async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    func openAndClose() async throws -> (() -> Bool) {
      let database = try SQLiteDatabase(path: path, file: .mustExist)
      let watched = WatchedDatabase(database)
      if isLost { try FileManager.default.removeItem(atPath: path) }
      do {
        try await watched.close(after: nil)
        #expect(!isLost, "it was closed")
      } catch {
        #expect(isLost, "\(error)")
      }
      return { [weak database] in database != nil }
    }
    let isHeld = try await openAndClose()
    #expect(isHeld() == isLost)
  }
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

/// Whoever cannot look does not know that all is well. The look at a closed database fails.
@Test func aLookThatFailsIsTrouble() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let database = try SQLiteDatabase(path: path, file: .mustExist)
    let watched = WatchedDatabase(database)
    #expect(await watched.trouble() == nil)
    await database.close()
    guard case .notKnown? = await watched.trouble() else {
      Issue.record("a look that failed was taken for one that found all well")
      return
    }
    await #expect(throws: StoreError.self) { try await watched.close(after: nil) }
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
    await database.close()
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
    await database.close()
  }
}
