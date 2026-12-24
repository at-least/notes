import Foundation
import Logging
import OneSQLite
import ServerTestSupport
import Testing

@testable import NotesStore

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

/// The file's stamp, and how many tables, indexes, views and triggers its schema holds.
private func formAndSize(of path: String) async throws -> (stamp: Int64?, objects: Int64?) {
  let database = try SQLiteDatabase(path: path, file: .mustExist)
  do {
    let read: (Int64?, Int64?) = try await database.read { tx in
      (try tx.value("PRAGMA user_version"), try tx.value("SELECT count(*) FROM sqlite_schema"))
    }
    await database.close()
    return read
  } catch {
    await database.close()
    throw error
  }
}

/// What came of the store's opening of the file at `path`: the words it was refused in, nil where it was opened, and
/// whether the file is byte for byte what it was, as one in WAL mode that was closed is to be: opening any other puts it
/// in that mode, and closing it folds its `-wal` into it.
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

/// Every file of `folder`, by its name, with its bytes.
private func files(in folder: URL) throws -> [String: Data] {
  try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    .reduce(into: [:]) { $0[$1.lastPathComponent] = try Data(contentsOf: $1) }
}

/// The path of `folder`, which is there, with no link in it. Foundation's `resolvingSymlinksInPath` is not it: it takes the
/// `/private` off that macOS's temporary folder really lies in.
private func pathWithNoLink(to folder: URL) throws -> String {
  let real = unsafe realpath(folder.path, nil)
  defer { unsafe free(real) }
  return unsafe String(cString: try #require(real, "realpath gave no path for \(folder.path)"))
}

/// Leaves at `path` the log alone of a database whose last row is in it.
private func leaveALogAlone(at path: String) async throws {
  let other = path + ".other"
  try await write(other, ["CREATE TABLE others (id TEXT PRIMARY KEY)"])
  let open = try SQLiteDatabase(path: other, file: .mustExist)
  do {
    try await open.write { tx in try tx.execute("INSERT INTO others VALUES ('a')") }
    try FileManager.default.copyItem(atPath: other + "-wal", toPath: path + "-wal")
    await open.close()
  } catch {
    await open.close()
    throw error
  }
  try FileManager.default.removeItem(atPath: other)
}

/// The disk is not mounted, or a copy that was put back lies elsewhere: an empty database made in its place would answer as a
/// healthy server does, and a device would set a password up in it whose key opens none of the notes.
@Test(arguments: [
  ("no file", "no database is at PATH: no file is there. "),
  ("no folder", "no database is at PATH: no file is there. "),
  ("a file of no bytes", "no database is at PATH: the file there is empty. "),
  ("a log alone", "no database is at PATH, and the log of the one that was there may hold "),
  ("a database with nothing in it", "PATH is a database with nothing in it, "),
])
func aStartMakesNoDatabaseAsAnEmptyOneWouldHideThatTheNotesAreElsewhere(
  what: String, words: String
) async throws {
  try await withTemporaryFolder { folder in
    var path = folder.appendingPathComponent("notes.db").path
    switch what {
    case "no folder": path = folder.appendingPathComponent("unmounted/notes.db").path
    case "a file of no bytes": try Data().write(to: URL(fileURLWithPath: path))
    case "a log alone": try await leaveALogAlone(at: path)
    case "a database with nothing in it": try await write(path, [])
    default: break
    }
    let before = try files(in: folder)
    let lines = KeptLines()
    var refusal: String?
    do {
      try await withStore(at: path, log: lines.logger(from: .trace)) { _ in }
    } catch {
      refusal = "\(error)"
    }
    let said = try #require(refusal, "a store was opened")
    #expect(said.hasPrefix(words.replacing("PATH", with: path)), "\(said)")
    #expect(!said.contains("\n"), "\(said)")
    for part in [
      "the disk it is on is mounted", "the path is right",
      "a copy that was put back lies elsewhere",
      "where no database of notes was ever there",
    ] {
      #expect(said.lowercased().contains(part), "\(said)")
    }
    // None is made beside a log, whatever command is run
    #expect(said.contains("`\(newOneByCommand)`") == (what != "a log alone"), "\(said)")
    #expect(lines.take().isEmpty)
    #expect(try files(in: folder) == before)
  }
}

@Test func aNewDatabaseIsSaidInOneLineWithItsPathAndIsEmpty() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let lines = KeptLines()
    try await makeNewDatabase(at: path, log: lines.logger(from: .trace))
    let logged = lines.take()
    #expect(logged.count == 1, "\(logged)")
    #expect(
      logged.first?.hasPrefix("made a new, empty database at \(path) in ") == true, "\(logged)")
    #expect(Array(try files(in: folder).keys) == ["notes.db"], "it was left open")
    #expect(try await formAndSize(of: path).stamp == 1)
    try await withStore(at: path, log: lines.logger(from: .trace)) { store async throws in
      #expect(try await store.changes(since: 0).notes.isEmpty)
      #expect(try await store.keyring() == nil)
    }
    #expect(
      lines.take() == ["opened the database at \(path): living notes: 0, keyring: none"])
  }
}

/// The path said is the one asked for, and the log is named where it lies, which is another place where a link leads to the
/// folder: SQLite keeps it beside the file that the link leads to. On macOS a link leads to every temporary folder.
@Test(
  arguments: ["a database of notes", "a file of no bytes", "another file", "a log alone"],
  [false, true])
func aNewDatabaseIsMadeOnlyWhereNothingIsAndWhatIsThereIsLeftAsItIs(
  what: String, isTheFolderReachedByALink: Bool
) async throws {
  try await withTemporaryFolder { temporary in
    let folder = temporary.appendingPathComponent("folder")
    let link = temporary.appendingPathComponent("link")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
    let path = (isTheFolderReachedByALink ? link : folder).appendingPathComponent("notes.db").path
    switch what {
    case "a database of notes": try await makeNewDatabase(at: path, log: silentLog)
    case "a log alone": try await leaveALogAlone(at: path)
    default:
      try Data((what == "another file" ? what : "").utf8).write(to: URL(fileURLWithPath: path))
    }
    let before = try files(in: folder)
    let expected =
      what == "a log alone"
      ? StoreError.logWithoutDatabase(
        path: path, log: try pathWithNoLink(to: folder) + "/notes.db-wal")
      : .notNew(path: path)
    await #expect(throws: expected) { try await makeNewDatabase(at: path, log: silentLog) }
    #expect(try files(in: folder) == before)
    #expect(!"\(expected)".contains("\n"))
    #expect("\(expected)".contains(path))
  }
}

/// Of the store's words for a start: a deleted note is none that lives.
@Test func aStartSaysWhichDatabaseItOpenedAndWhatThatHolds() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await withStore(onANewDatabaseAt: path) { store in
      let epoch = Epoch.make()
      for (id, content) in [("a", NoteContent.living(Data("x".utf8))), ("b", .deleted)] {
        _ = try await store.putNote(
          id: id, base: .none, sameAsBase: false, content: content, actedOn: epoch, epoch: epoch,
          now: 0)
      }
      _ = try await store.putKeyring(
        base: 0, blob: Data("k".utf8), actedOn: epoch, epoch: epoch)
    }
    let lines = KeptLines()
    try await withStore(at: path, log: lines.logger(from: .trace)) { _ in }
    #expect(lines.take() == ["opened the database at \(path): living notes: 1, keyring: yes"])
  }
}

/// The statement that fails comes after all that make the database, its stamp too.
@Test func aNewDatabaseIsMadeWholeOrNotAtAll() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let database = try SQLiteDatabase(path: path, file: .mustBeNew)
    await #expect(throws: SQLiteError.self) {
      try await Store.makeTables(
        in: database, by: Store.newDatabase + ["INSERT INTO no_such_table VALUES (1)"])
    }
    await database.close()
    let left = try await formAndSize(of: path)
    #expect(left.stamp == 0)
    #expect(left.objects == 0)
  }
}

/// Whatever is in it: a file that is not this server's is not its to write into. A view alone is no table, and one named
/// as a table of this server's would stop the making of that.
@Test(arguments: [
  ["CREATE TABLE notes (id TEXT PRIMARY KEY)", "INSERT INTO notes VALUES ('a')"],
  ["CREATE TABLE others (id TEXT PRIMARY KEY)", "INSERT INTO others VALUES ('a')"],
  ["CREATE VIEW others AS SELECT 1 AS id"],
  ["CREATE VIEW keyring AS SELECT 1 AS id"],
])
func aDatabaseFromBeforeThisServerIsRefusedInWords(statements: [String]) async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await write(path, statements.map { SQL(trusted: $0) })
    let opening = try await opening(of: path)
    #expect(
      opening.refusal
        == "\(path) is not empty and has no form (its PRAGMA user_version is 0), as a database from before this server. "
        + "This server does not read it, and no table and no row in it was changed: first stop the service, as a start "
        + "between two moves mixes this file with the new one, then move the file into another folder, with its -wal "
        + "and -shm where they are there, each under the name it has, and only then make a new, empty database with "
        + "`\(newOneByCommand)` and start the service"
    )
    #expect(opening.isFileAsItWas)
  }
}

/// A start that is refused folds the `-wal` into the file as it closes it, unless another process has the file open or
/// the start is stopped before: then the last rows are in the `-wal` alone, and go with it. The files are taken here as
/// they stand while another connection has them open, which is what is left on the disk where that process is killed.
@Test func aDatabaseMovedAwayAsTheRefusalSaysKeepsTheRowThatIsInItsLogAlone() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("open.db").path
    let left = folder.appendingPathComponent("left")
    let aside = folder.appendingPathComponent("aside")
    for made in [left, aside] {
      try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
    }
    let names = ["notes.db", "notes.db-wal", "notes.db-shm"]
    let last = "the last row"
    try await write(path, ["CREATE TABLE others (id TEXT PRIMARY KEY)"])
    let other = try SQLiteDatabase(path: path, file: .mustExist)
    do {
      try await other.write { tx in try tx.execute("INSERT INTO others VALUES (\(last))") }
      #expect(try await opening(of: path).refusal != nil)
      for (suffix, name) in zip(["", "-wal", "-shm"], names) {
        try FileManager.default.copyItem(
          atPath: path + suffix, toPath: left.appendingPathComponent(name).path)
      }
      await other.close()
    } catch {
      await other.close()
      throw error
    }

    let file = try Data(contentsOf: left.appendingPathComponent("notes.db"))
    try #require(file.range(of: Data(last.utf8)) == nil, "the row was to be in the -wal alone")
    // As the words say: with no service running, all three moved, and only then a new database
    for name in names {
      try FileManager.default.moveItem(
        at: left.appendingPathComponent(name), to: aside.appendingPathComponent(name))
    }
    try await withStore(onANewDatabaseAt: left.appendingPathComponent("notes.db").path) {
      store async throws in
      #expect(try await store.changes(since: 0).notes.isEmpty)
    }
    let moved = try SQLiteDatabase(
      path: aside.appendingPathComponent("notes.db").path, file: .mustExist)
    do {
      let rows: [String] = try await moved.read { tx in try tx.values("SELECT id FROM others") }
      #expect(rows == [last])
      await moved.close()
    } catch {
      await moved.close()
      throw error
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
    #expect(
      refusal.hasPrefix("\(path) \(words): no table and no row in it was changed; "), "\(refusal)")
    #expect(opening.isFileAsItWas)
  }
}
