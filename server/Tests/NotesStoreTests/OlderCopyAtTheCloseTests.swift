import Foundation
import Logging
import OneSQLite
import ServerTestSupport
import Testing

@testable import NotesStore

/// What a server that serves on does over an older copy of its database, which was written over the file by its bytes, as `cp` does.
/// No look at the files tells it and no call here meets damage, so the close alone can.
private enum AfterTheCopy: CaseIterable {
  case nothing
  /// The number of its save is one more than that of the last one before the copy, as the connection that writes has the page of
  /// that number in its memory.
  case aSave
}

private let epoch = Epoch.make()

/// Saves a note of its own for each of `ids`, each with a blob of several pages.
private func save(_ ids: Range<Int>, into store: Store) async throws {
  for id in ids {
    let put = try await store.putNote(
      id: "note \(id)", base: .none, sameAsBase: false,
      content: .living(Data(repeating: UInt8(id), count: 10_000)), actedOn: epoch, epoch: epoch,
      now: 1)
    guard case .written = put else {
      Issue.record("putNote of the new note \(id) gave \(put), wanted .written")
      return
    }
  }
}

/// The error of the store's end, nil where it closed.
private func endOfAStore(
  at path: String, log: Logger = silentLog, _ body: (Store) async throws -> Void
) async throws -> StoreError? {
  do {
    try await withStore(at: path, log: log, body)
    return nil
  } catch let error as StoreError { return error }
}

/// The close would write the log into the older copy, and the saves that the memory of this server alone has would be gone.
@Test(arguments: AfterTheCopy.allCases)
private func anOlderCopyWrittenOverTheFileOfAnOpenStoreLeavesItOpenAndTheFilesAsTheyAre(
  after: AfterTheCopy
) async throws {
  try await withTemporaryFolder { folder in
    let file = folder.appendingPathComponent("notes.db")
    try await withStore(onANewDatabaseAt: file.path) { try await save(0..<2, into: $0) }
    let older = try Data(contentsOf: file)

    var left: [String: Data] = [:]
    let ended = try await endOfAStore(at: file.path) { store in
      try await save(2..<20, into: store)
      // As SQLite does by itself once the log is long: the pages of the last saves are in the file alone then
      try await asAnotherProgram(at: file.path) { try await $0.emptyWriteAheadLog() }
      if after == .aSave { try await save(20..<21, into: store) }
      try writeInPlace(older, over: file)
      if after == .aSave { try await save(21..<22, into: store) }
      left = try fileAndLog(in: folder)
    }

    switch (after, ended) {
    case (.nothing, .leftOpen(.notAsLeft(.lowerKey(let table, let found, let noted)), nil)?):
      #expect(table == "notes")
      #expect(found == 2)
      #expect(noted == 20)
    case (.aSave, .leftOpen(.notAsLeft(.damagedPages(let lines)), nil)?):
      #expect(!lines.isEmpty)
      #expect(!lines.contains("ok"), "\(lines)")
    default:
      Issue.record(
        "the end of a store over an older copy, with \(after) after it, was \(ended.map { "\($0)" } ?? "a close"), wanted StoreError.leftOpen with .notAsLeft, of \(after == .nothing ? "a lower key" : "damaged pages")"
      )
    }
    if let ended { #expect(exitStatus(of: ended) == 90) }
    #expect(try fileAndLog(in: folder) == left)
  }
}

/// The database that every other test here damages, with a keyring besides, whose version is noted too.
@Test func aSoundDatabaseIsClosedOnceItWasReadWholeAndItsLogIsGone() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let lines = KeptLines()
    try await withStore(at: path, log: lines.logger(from: .info)) { store in
      try await save(0..<20, into: store)
      _ = try await store.putKeyring(base: 0, blob: Data("k".utf8), actedOn: epoch, epoch: epoch)
      #expect(FileManager.default.fileExists(atPath: path + "-wal"))
      _ = lines.take()
    }
    let said = lines.take()
    try #require(said.count == 2, "\(said)")
    #expect(said[0].hasPrefix("reading every page of the database, "), "\(said)")
    #expect(said[1].hasPrefix("the reading before the close ended after "), "\(said)")
    #expect(!FileManager.default.fileExists(atPath: path + "-wal"))
    #expect(try ServerTestSupport.files(in: folder).keys.sorted() == ["notes.db"])
  }
}

/// A table whose highest key the close asks for.
private enum KeptTable: String, CaseIterable {
  case notes, revisions, keyring

  /// `key` for this table, and none for the others.
  func keys(_ key: Int64) -> HighestKeys {
    var keys = HighestKeys()
    switch self {
    case .notes: keys.notes = key
    case .revisions: keys.revisions = key
    case .keyring: keys.keyring = key
    }
    return keys
  }
}

/// Runs `body` over a connection of its own to the database at `path`, which the store has open.
private func asAnotherProgram(at path: String, _ body: (SQLiteDatabase) async throws -> Void)
  async throws
{
  let other = try SQLiteDatabase(path: path, file: .mustExist)
  let ended: Result<Void, any Error>
  do { ended = .success(try await body(other)) } catch { ended = .failure(error) }
  await closeAndSeeItClosed(other)
  try ended.get()
}

/// What `watched` ends in at its close, by its words, as the refusal of a lower key has all that it is asked for in them.
private func wordsOfTheClose(of watched: WatchedDatabase) async -> String {
  do throws(StoreError) {
    try await watched.close(after: nil, log: silentLog)
    return "a close"
  } catch { return "\(error)" }
}

/// Another program deletes the rows, which is the one way for a test to have a table's highest key go back in a sound file. A store
/// that saved nothing compares with the keys that it found as it was opened.
@Test(arguments: KeptTable.allCases, [true, false])
private func theHighestKeyOfEachTableIsComparedWithTheSavesAndWithWhatTheOpenFound(
  table: KeptTable, theStoreSaved: Bool
) async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    func saveThree(into store: Store) async throws {
      try await save(0..<3, into: store)
      for base in [Int64(0), 1, 2] {
        _ = try await store.putKeyring(
          base: base, blob: Data("k".utf8), actedOn: epoch, epoch: epoch)
      }
    }
    try await withStore(onANewDatabaseAt: path) { store in
      if !theStoreSaved { try await saveThree(into: store) }
    }
    let ended = try await endOfAStore(at: path) { store in
      if theStoreSaved { try await saveThree(into: store) }
      try await asAnotherProgram(at: path) { other in
        try await other.write { tx in _ = try tx.execute(SQL(trusted: "DELETE FROM \(table)")) }
      }
    }
    #expect(
      ended
        == .leftOpen(
          .notAsLeft(.lowerKey(table: table.rawValue, found: 0, noted: 3)), runEndedIn: nil))
  }
}

/// An older copy gives lower keys with no error, and a save over it is confirmed under one of them.
@Test(arguments: KeptTable.allCases)
private func aLowerKeyIsNeverNotedInThePlaceOfAHigherOne(table: KeptTable) async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let watched = WatchedDatabase(try SQLiteDatabase(path: path, file: .mustExist))
    await watched.note(table.keys(5))
    try await watched.write { _, keys in keys = table.keys(4) }
    let words = await wordsOfTheClose(of: watched)
    #expect(
      words.hasPrefix("the highest key in the table \(table) is 0, and it was 5 before, "),
      "\(words)")
  }
}

/// Its rows never were there, so its keys would keep a sound database from its close.
@Test func theKeysOfAWriteThatWasRolledBackAreNotNoted() async throws {
  struct Thrown: Error {}
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let watched = WatchedDatabase(try SQLiteDatabase(path: path, file: .mustExist))
    await watched.note(HighestKeys())
    await #expect(throws: Thrown.self) {
      try await watched.write { _, keys in
        keys.notes = 5
        throw Thrown()
      }
    }
    #expect(await wordsOfTheClose(of: watched) == "a close")
  }
}

/// Whoever cannot ask does not know that the file is the one that the store left.
@Test func aDatabaseThatCannotBeAskedForItsKeysStaysOpen() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let ended = try await endOfAStore(at: path) { _ in
      try await asAnotherProgram(at: path) { other in
        try await other.write { tx in _ = try tx.execute("DROP TABLE revisions") }
      }
    }
    guard case .leftOpen(.notAsLeft(.notAsked(let reason)), nil)? = ended else {
      Issue.record(
        "the end of a store whose table revisions is gone was \(ended.map { "\($0)" } ?? "a close"), wanted StoreError.leftOpen with .notAsked"
      )
      return
    }
    #expect(reason.contains("no such table: revisions"), "\(reason)")
  }
}

/// SQLite's check tells such a row in the same lines as damage, and by OneSQLite's README it is none: the file is whole.
@Test func aRowThatBreaksARuleOfItsTableIsSaidAndTheDatabaseClosed() async throws {
  try await withTemporaryFolder { folder in
    let file = folder.appendingPathComponent("notes.db")
    try await withStore(onANewDatabaseAt: file.path) { store in
      _ = try await store.putKeyring(base: 0, blob: Data([1]), actedOn: epoch, epoch: epoch)
    }
    // SQLite's form of a row: the length of the head, then the types of the values, 9 for the number 1 and 8 for a 0
    var bytes = try Data(contentsOf: file)
    let version = try #require(bytes.range(of: Data([4, 0, 9, 14, 1])))
    bytes.replaceSubrange(version, with: Data([4, 0, 8, 14, 1]))
    try bytes.write(to: file)

    let lines = KeptLines()
    let ended = try await endOfAStore(at: file.path, log: lines.logger(from: .warning)) { _ in }
    #expect(ended == nil)
    let said = lines.take()
    try #require(said.count == 1, "\(said)")
    #expect(
      said[0].hasPrefix(
        "close the database: PRAGMA quick_check said: CHECK constraint failed in keyring. "),
      "\(said)")
  }
}
