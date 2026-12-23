import Foundation
import Logging
import NotesStore
import OneSQLite
import ServerTestSupport
import Testing

/// Runs one write over the file at `path`, made where it is missing, from outside the store.
private func write(_ path: String, _ statements: [SQL]) async throws {
  let database = try SQLiteDatabase(path: path, file: .madeIfMissing)
  do {
    try await database.write { tx in for statement in statements { try tx.execute(statement) } }
    await database.close()
  } catch {
    await database.close()
    throw error
  }
}

private func stamp(of path: String) async throws -> Int64? {
  let database = try SQLiteDatabase(path: path, file: .mustExist)
  do {
    let stamp: Int64? = try await database.read { tx in try tx.value("PRAGMA user_version") }
    await database.close()
    return stamp
  } catch {
    await database.close()
    throw error
  }
}

/// What came of the store's opening of the file at `path`: the words it was refused in, nil where it was opened, and
/// whether the file is byte for byte what it was.
private func opening(of path: String) async throws -> (refusal: String?, isFileAsItWas: Bool) {
  let file = URL(fileURLWithPath: path)
  let before = try Data(contentsOf: file)
  var refusal: String?
  do {
    try await withStore(at: path) { _ in }
  } catch {
    refusal = "\(error)"
  }
  return (refusal, try Data(contentsOf: file) == before)
}

/// A database that is not where it was looked for shows by the line: that server answers, and has no notes.
@Test func aStartThatMakesANewDatabaseSaysSoInOneLineWithItsPath() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let lines = KeptLines()
    try await withStore(at: path, log: lines.logger(from: .trace)) { _ in }
    let logged = lines.take()
    #expect(logged.count == 1, "\(logged)")
    #expect(
      logged.first?.hasPrefix("made a new, empty database at \(path) in ") == true, "\(logged)")
    #expect(try await stamp(of: path) == 1)
    try await withStore(at: path, log: lines.logger(from: .trace)) { _ in }
    #expect(lines.take().isEmpty, "a file that was there already was said to be new")
  }
}

/// Whatever its tables are called: a file with none of this server's names in it is not its to write into either.
@Test(arguments: ["notes", "others"])
func aDatabaseFromBeforeThisServerIsRefusedInWordsThatHoldTheWayOut(table: String) async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await write(
      path,
      [
        "CREATE TABLE \(identifier: table) (id TEXT PRIMARY KEY, version INTEGER NOT NULL)",
        "INSERT INTO \(identifier: table) VALUES ('a', 1)",
      ])
    let opening = try await opening(of: path)
    #expect(
      opening.refusal
        == "\(path) is a database from before this server, with tables and no form (its PRAGMA user_version is 0). "
        + "This server does not read it, and nothing in it was changed: move the file aside, with its -wal and -shm "
        + "where they are there, and start the server again, which then makes a new, empty database"
    )
    #expect(opening.isFileAsItWas)

    for suffix in ["", "-wal", "-shm"] where FileManager.default.fileExists(atPath: path + suffix) {
      try FileManager.default.moveItem(atPath: path + suffix, toPath: path + ".aside" + suffix)
    }
    try await withStore(at: path) { store async throws in
      #expect(try await store.changes(since: 0).notes.isEmpty)
    }
  }
}

@Test(arguments: [
  (
    Int64(2),
    "is of form 2 (its PRAGMA user_version), later than form 1, the last this server reads"
  ),
  (-1, "has PRAGMA user_version -1, which no server of this repository wrote"),
])
func aFileOfAFormThisServerDoesNotReadIsRefused(stamp: Int64, words: String) async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await write(
      path,
      ["CREATE TABLE notes (id TEXT PRIMARY KEY)", "PRAGMA user_version = \(literal: stamp)"])
    let opening = try await opening(of: path)
    let refusal = try #require(opening.refusal, "the store opened a file stamped \(stamp)")
    #expect(refusal.hasPrefix("\(path) \(words): nothing in it was changed; "), "\(refusal)")
    #expect(opening.isFileAsItWas)
  }
}
