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

/// How an older copy that is written over the file was made.
private enum OlderCopy: CaseIterable {
  case byItsBytes
  /// Its first page says that it is no database with a log.
  case byVacuumInto

  /// The bytes of one of the closed database at `file`.
  func bytes(of file: URL, in folder: URL) async throws -> Data {
    guard self == .byVacuumInto else { return try Data(contentsOf: file) }
    let copy = folder.appendingPathComponent("copy.db")
    try await asAnotherProgram(at: file.path) { try await $0.writeCopy(to: copy.path) }
    let bytes = try Data(contentsOf: copy)
    try FileManager.default.removeItem(at: copy)
    return bytes
  }
}

/// Each connection that reads has the page of the keyring in its memory from before the copy, and gives the later version from there.
/// The file has the earlier one, in which the last password is not.
@Test(arguments: OlderCopy.allCases)
private func anOlderKeyringThatTheMemoryOfTheConnectionsHidesLeavesTheDatabaseOpen(
  copy: OlderCopy
) async throws {
  try await withTemporaryFolder { folder in
    let file = folder.appendingPathComponent("notes.db")
    try await withStore(onANewDatabaseAt: file.path) { store in
      _ = try await store.putKeyring(base: 0, blob: Data([1]), actedOn: epoch, epoch: epoch)
    }
    let older = try await copy.bytes(of: file, in: folder)
    // SQLite's number in the first page for a database with a log, and for one without
    #expect(older[18] == (copy == .byItsBytes ? 2 : 1))

    var left: [String: Data] = [:]
    let ended = try await endOfAStore(at: file.path) { store in
      _ = try await store.putKeyring(base: 1, blob: Data([2]), actedOn: epoch, epoch: epoch)
      try await asAnotherProgram(at: file.path) { try await $0.emptyWriteAheadLog() }
      for _ in 1...40 { _ = try await store.keyring() }
      try writeInPlace(older, over: file)
      #expect(try await store.keyring()?.version == 2)
      left = try fileAndLog(in: folder)
    }

    switch (copy, ended) {
    case (.byItsBytes, .leftOpen(.notAsLeft(let answer), nil)?):
      #expect(answer == .lowerKey(table: "keyring", found: 1, noted: 2))
    case (.byVacuumInto, .leftOpen(.notAsLeft(.notAsked(let reason)), nil)?):
      #expect(reason.hasPrefix("the database could not be opened a second time, "), "\(reason)")
    default:
      Issue.record(
        "the end of a store over an older keyring, a copy \(copy), was \(ended.map { "\($0)" } ?? "a close"), wanted StoreError.leftOpen with .notAsLeft"
      )
    }
    if let ended { #expect(exitStatus(of: ended) == 90) }
    #expect(try fileAndLog(in: folder) == left)
  }
}

/// Calls `act` as a line that begins with `start` is logged, before the call that logs it goes on.
private struct ActingLog: LogHandler {
  let start: String
  let act: @Sendable () -> Void
  var logLevel: Logger.Level = .info
  var metadata: Logger.Metadata = [:]

  func log(event: LogEvent) {
    if "\(event.message)".hasPrefix(start) { act() }
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }
}

/// The close reads the pages through a second open of the path, and what comes to the path after its first look is another file to
/// that one: whole, and with keys that are as high. Closed, it would write the log of the store into it.
@Test(arguments: [false, true])
func anotherFileThatComesToThePathBeforeTheSecondOpenLeavesItOpen(theLogIsEmpty: Bool) async throws
{
  try await withTemporaryFolder { folder in
    let file = folder.appendingPathComponent("notes.db")
    let away = folder.appendingPathComponent("away.db")
    let other = folder.appendingPathComponent("other.db")
    try await withStore(onANewDatabaseAt: file.path) { try await save(0..<2, into: $0) }
    try await withStore(onANewDatabaseAt: other.path) { try await save(0..<9, into: $0) }
    let its = try Data(contentsOf: other)
    let handler = ActingLog(start: "reading every page of the database, ") {
      #expect(throws: Never.self) {
        try FileManager.default.moveItem(at: file, to: away)
        try FileManager.default.moveItem(at: other, to: file)
      }
    }
    var left: [String: Data] = [:]
    let ended = try await endOfAStore(
      at: file.path, log: Logger(label: "test", factory: { _ in handler })
    ) { store in
      try await save(2..<4, into: store)
      if theLogIsEmpty {
        try await asAnotherProgram(at: file.path) { try await $0.emptyWriteAheadLog() }
      }
      left = try fileAndLog(in: folder)
    }
    guard case .leftOpen(.lost(let files), nil)? = ended else {
      Issue.record(
        "the end of a store whose file was replaced after the first look was \(ended.map { "\($0)" } ?? "a close"), wanted StoreError.leftOpen with .lost"
      )
      return
    }
    #expect(files.map(\.path) == [file.path])
    let now = try ServerTestSupport.files(in: folder)
    #expect(now["away.db"] == left["notes.db"])
    #expect(now["notes.db"] == its)
    #expect(now["notes.db-wal"] == left["notes.db-wal"])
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

/// SQLite's check tells such a row in the same lines as damage, and by OneSQLite's README it is none: the file is whole. The type
/// is that of the keyring's version, in SQLite's form of a row: 8 for a 0 and 0 for a NULL.
@Test(arguments: [
  (UInt8(8), "CHECK constraint failed in keyring"), (0, "NULL value in keyring.version"),
])
func aRowThatBreaksARuleOfItsTableIsSaidAndTheDatabaseClosed(type: UInt8, line: String)
  async throws
{
  try await withTemporaryFolder { folder in
    let file = folder.appendingPathComponent("notes.db")
    try await withStore(onANewDatabaseAt: file.path) { store in
      _ = try await store.putKeyring(base: 0, blob: Data([1]), actedOn: epoch, epoch: epoch)
    }
    // The length of the head, then the types of the values, 9 for the number 1
    var bytes = try Data(contentsOf: file)
    let version = try #require(bytes.range(of: Data([4, 0, 9, 14, 1])))
    bytes.replaceSubrange(version, with: Data([4, 0, type, 14, 1]))
    try bytes.write(to: file)

    let lines = KeptLines()
    let ended = try await endOfAStore(at: file.path, log: lines.logger(from: .warning)) { _ in }
    #expect(ended == nil)
    let said = lines.take()
    try #require(said.count == 1, "\(said)")
    #expect(
      said[0].hasPrefix("close the database: PRAGMA quick_check said: \(line). "), "\(said)")
  }
}

/// A database of 105 notes for the check of its pages, which comes to its lines row by row.
private struct RowsToDamage {
  static let notes = 105
  private(set) var bytes: Data
  /// Where the head of each note's row begins, in the order in which the check comes to them.
  private let heads: [Int]

  /// Leaves the sound database closed at `file`.
  init(at file: URL) async throws {
    try await makeNewDatabase(at: file.path, log: silentLog)
    let database = try SQLiteDatabase(path: file.path, file: .mustExist)
    try await database.write { tx in
      for row in 1...Self.notes {
        // An id of 8 bytes and versions of 2, so that each head begins with the same types, which no other table's has
        let id = "note \(row + 100)"
        try tx.execute(
          "INSERT INTO notes (id, save_number, versions, seq, deleted, blob, updated_at) VALUES (\(id), 1, '{}', \(row), 0, x'01', 1)"
        )
      }
    }
    // Pages that were split hold what was moved out of them until they are written anew
    try await database.vacuum()
    await closeAndSeeItClosed(database)
    bytes = try Data(contentsOf: file)
    var heads: [Int] = []
    var from = bytes.startIndex
    while let head = bytes[from...].range(of: Data([8, 29, 9, 17])) {
      heads.append(head.lowerBound)
      from = head.upperBound
    }
    try #require(heads.count == Self.notes, "\(heads.count) heads of rows of notes")
    // SQLite fills a page from its end, and all of the rows are on one page
    self.heads = heads.reversed()
  }

  /// The number of the save is 0 in the place of 1, which breaks a rule of the table and leaves the file whole.
  mutating func breakARule(ofTheFirst rows: Int) {
    for head in heads.prefix(rows) { bytes[head + 2] = 8 }
  }

  /// The last row's head is longer than the row.
  mutating func damageTheLastRow() { bytes[heads[heads.count - 1]] = 127 }
}

/// SQLite ends its check at its bound of lines, before it comes to the damaged row, and gives only lines that a whole file gives too.
@Test func aCheckThatEndedAtItsBoundLeavesTheDatabaseOpen() async throws {
  try await withTemporaryFolder { folder in
    let file = folder.appendingPathComponent("notes.db")
    var rows = try await RowsToDamage(at: file)
    rows.breakARule(ofTheFirst: RowsToDamage.notes - 1)
    rows.damageTheLastRow()
    // With room for more lines the check does come to it
    let damaged = folder.appendingPathComponent("damaged.db")
    try rows.bytes.write(to: damaged)
    let asked = try SQLiteDatabase(path: damaged.path, file: .mustExist)
    let whole: [String] = try await asked.read { tx in
      try tx.values(#"SELECT "quick_check" FROM pragma_quick_check(200)"#)
    }
    #expect(whole.contains("database disk image is malformed"), "\(whole.suffix(2))")
    await asked.closeGivingUpLostFiles()

    let lines = KeptLines()
    var left: [String: Data] = [:]
    let ended = try await endOfAStore(at: file.path, log: lines.logger(from: .warning)) { store in
      try writeInPlace(rows.bytes, over: file)
      _ = try await store.putKeyring(base: 0, blob: Data([1]), actedOn: epoch, epoch: epoch)
      left = try fileAndLog(in: folder)
    }
    let rule = "CHECK constraint failed in notes"
    #expect(
      ended
        == .leftOpen(
          .notAsLeft(.checkEndedAtItsBound(Array(repeating: rule, count: 100))), runEndedIn: nil))
    if let ended {
      #expect(exitStatus(of: ended) == 90)
      #expect(
        "\(ended)".contains(
          "ended at its bound of 100 lines, so the rest of the file was not looked at"))
    }
    #expect(try fileAndLog(in: folder) == left)
    // They say that the database is closed all the same
    #expect(lines.take() == [])
  }
}

@Test func aCheckThatEndedOneLineBeforeItsBoundHasTheDatabaseClosed() async throws {
  try await withTemporaryFolder { folder in
    let file = folder.appendingPathComponent("notes.db")
    var rows = try await RowsToDamage(at: file)
    let broken = WatchedDatabase.mostLinesOfTheCheck - 1
    rows.breakARule(ofTheFirst: broken)
    try writeInPlace(rows.bytes, over: file)
    let lines = KeptLines()
    let ended = try await endOfAStore(at: file.path, log: lines.logger(from: .warning)) { _ in }
    #expect(ended == nil)
    #expect(lines.take().count == broken)
    #expect(try ServerTestSupport.files(in: folder).keys.sorted() == ["notes.db"])
  }
}
