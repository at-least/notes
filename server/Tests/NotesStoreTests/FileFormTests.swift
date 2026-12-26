import Foundation
import Logging
import OneSQLite
import OneSQLiteTesting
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

private let steps = "https://github.com/at-least/one-sqlite#"

/// The condition under which the file at `path` may be moved away: asked as root, as `lsof` leaves out the programs of other
/// users otherwise, and with what it prints where there is none.
private func noProgramHasOpen(_ path: String) -> String {
  "`sudo lsof '\(path)'` names no program that has it open (it prints nothing then but warnings of other file systems, and "
    + "ends with the exit status 1; without `sudo` it leaves out the programs of other users and does not say so)"
}

/// Which of what is said beside the command that makes a new database is not in `said`: each condition under which it may be
/// given, and the steps where a database was there, whose end can be a new one too.
private func notSaidBesideTheCommand(_ said: String, steps section: String) -> [String] {
  [
    "`\(newOneByCommand)`", "no database of notes was ever at this path", "you do not know",
    "a wrong step ", steps + section,
    "taken to their end, say to make a new, empty database",
  ].filter { !said.contains($0) }
}

/// The disk is not mounted, or a copy that was put back lies elsewhere: an empty database made in its place would answer as a
/// healthy server does, and a device would set a password up in it whose key opens none of the notes. OneSQLite's words come
/// first and whole, as they name the files and the steps by which the rows of a lost database are saved.
@Test(arguments: [
  ("no file", "an-empty-file-without-a-log"), ("no folder", "an-empty-file-without-a-log"),
  ("a file of no bytes", "an-empty-file-without-a-log"),
  ("a database with nothing in it", "a-file-that-is-no-database"),
])
func aStartMakesNoDatabaseAsAnEmptyOneWouldHideThatTheNotesAreElsewhere(
  what: String, section: String
) async throws {
  try await withTemporaryFolder { folder in
    var path = folder.appendingPathComponent("notes.db").path
    switch what {
    case "no folder": path = folder.appendingPathComponent("unmounted/notes.db").path
    case "a file of no bytes": try Data().write(to: URL(fileURLWithPath: path))
    case "a database with nothing in it": try await write(path, [])
    default: break
    }
    let before = try files(in: folder)
    let lines = KeptLines()
    let refusal = try #require(
      await #expect(throws: StoreError.self) {
        try await withStore(at: path, log: lines.logger(from: .trace)) { _ in }
      })
    let said = "\(refusal)"
    if case .noDatabase(let packages, _) = refusal {
      #expect(said.hasPrefix("\(packages). "), "\(said)")
      #expect(said.contains("the disk that the path belongs on is seen to be mounted"), "\(said)")
    } else {
      #expect(refusal == .nothingInDatabase(path: path, madeBy: newOneByCommand))
    }
    #expect(!said.contains("\n"), "\(said)")
    #expect(notSaidBesideTheCommand(said, steps: section) == [], "\(said)")
    // The command refuses an empty file, so that is moved first
    #expect(said.contains(noProgramHasOpen(path)) == what.hasPrefix("a "), "\(said)")
    #expect(said.contains("lsof") == what.hasPrefix("a "), "\(said)")
    #expect(lines.take().isEmpty)
    #expect(try files(in: folder) == before)
  }
}

@Test func thePathInACommandOfARefusalIsOneWordOfTheShell() {
  let said = "\(StoreError.nothingInDatabase(path: "/it's here/notes.db", madeBy: newOneByCommand))"
  #expect(said.contains(#"`sudo lsof '/it'\''s here/notes.db'` names no program"#), "\(said)")
}

/// The server has nothing to add to what OneSQLite says of these, least of all a way to a new database.
@Test(arguments: ["a log alone", "another file", "a path through a file"])
func aStartThatOneSQLiteRefusesForAnotherReasonSaysItInItsWordsAlone(what: String) async throws {
  try await withTemporaryFolder { folder in
    var path = folder.appendingPathComponent("notes.db").path
    if what == "a log alone" {
      try await leaveALogAlone(at: path)
    } else {
      try Data(what.utf8).write(to: URL(fileURLWithPath: path))
    }
    if what == "a path through a file" { path += "/notes.db" }
    let before = try files(in: folder)
    let refusal = try #require(
      await #expect(throws: SQLiteError.self) { try await withStore(at: path) { _ in } })
    switch refusal {
    case .logWithoutDatabase: #expect(what == "a log alone")
    case .cannotOpen(_, _, let failure):
      #expect(what == "another file")
      #expect(failure.isNotADatabase, "\(failure)")
    case .noFile(_, log: nil): #expect(what == "a path through a file")
    default: Issue.record("\(refusal)")
    }
    #expect(!"\(refusal)".contains("\n"), "\(refusal)")
    for (name, bytes) in before { #expect(try files(in: folder)[name] == bytes, "\(name)") }
  }
}

/// The words of the refusal are what the program writes into the journal. The open that is refused puts no other database at
/// the path, and the next start finds the last save.
@Test(arguments: [SQLiteFileBeside.log, .sharedMemory])
func aStartThatLosesAFileBesideTheDatabaseSaysWhatBecameOfItAndTheNextFindsTheSaves(
  lost: SQLiteFileBeside
) async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let left = folder.appendingPathComponent("left.db").path
    try await withStore(onANewDatabaseAt: path) { store in
      let epoch = Epoch.make()
      _ = try await store.putKeyring(base: 0, blob: Data("k".utf8), actedOn: epoch, epoch: epoch)
      for suffix in ["", "-wal"] {
        try FileManager.default.copyItem(atPath: path + suffix, toPath: left + suffix)
      }
    }
    let refusal = try await losing(lost, duringTheOpenOf: left) {
      await #expect(throws: SQLiteError.self) { try await withStore(at: left) { _ in } }
    }
    guard case .cannotOpen(_, _, let failure)? = refusal else {
      Issue.record("refused by \(String(describing: refusal))")
      return
    }
    let said = refusal.map { "\($0)" } ?? ""
    #expect(said.contains("\(steps)a-file-that-was-replaced-during-the-open"), "\(said)")
    #expect(!said.contains("\n"), "\(said)")
    if lost == .log {
      #expect(try #require(failure.lostLog).writes == .copied)
      #expect(said.contains("this open has copied the writes of the log from before"), "\(said)")
    } else {
      #expect(failure.lostLog == nil)
    }
    try await withStore(at: left) { store async throws in
      #expect(try await store.keyring()?.blob == Data("k".utf8))
    }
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
    let said: String
    if what == "a log alone" {
      let refusal = await #expect(throws: SQLiteError.self) {
        try await makeNewDatabase(at: path, log: silentLog)
      }
      let log = try pathWithNoLink(to: folder) + "/notes.db-wal"
      #expect(refusal == .logWithoutDatabase(path: path, log: log))
      said = refusal.map { "\($0)" } ?? ""
    } else {
      let refusal = await #expect(throws: StoreError.self) {
        try await makeNewDatabase(at: path, log: silentLog)
      }
      #expect(refusal == .notNew(.fileExists(path: path), path: path))
      said = refusal.map { "\($0)" } ?? ""
      #expect(said.hasPrefix("\(SQLiteError.fileExists(path: path)). "), "\(said)")
      for section in ["an-empty-file-without-a-log", "a-file-that-is-no-database"] {
        #expect(said.contains(steps + section), "\(said)")
      }
      #expect(said.contains(noProgramHasOpen(path)), "\(said)")
      // The steps are for a file in the place of the database: taken with a sound one that is served, they move it away
      let sound = try #require(
        said.range(
          of:
            "Where it is the database of notes, start the server, which opens it, unless it runs already, and do nothing else. "
        ), "\(said)")
      let other = try #require(said.range(of: "In every other case, "), "\(said)")
      #expect(sound.upperBound < other.lowerBound, "\(said)")
      #expect(
        said.contains(
          "taken to their end, say to make a new, empty database, this command, run again, makes it"
        ),
        "\(said)")
    }
    #expect(try files(in: folder) == before)
    #expect(!said.contains("\n"), "\(said)")
    #expect(said.contains(path), "\(said)")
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
    let said = try #require(opening.refusal, "the store opened it")
    #expect(
      said.hasPrefix(
        "\(path) is not empty and has no form (its PRAGMA user_version is 0), as a database from before this server. "
      ), "\(said)")
    #expect(said.contains("no table and no row in it was changed"), "\(said)")
    // An earlier server under another unit can have the file open once this service is stopped
    let stop = try #require(said.range(of: "first stop the service"), "\(said)")
    let look = try #require(said.range(of: noProgramHasOpen(path)), "\(said)")
    let move = try #require(said.range(of: "then move the file into a new folder"), "\(said)")
    #expect(stop.upperBound < look.lowerBound, "\(said)")
    #expect(look.upperBound < move.lowerBound, "\(said)")
    #expect(
      said.contains(
        "taken to their end, say to make a new, empty database, `\(newOneByCommand)` makes it"),
      "\(said)")
    #expect(
      said.contains(
        "with its -wal, which is to have no bytes, its -shm and its -journal, where they are there, each under the name it has"
      ),
      "\(said)")
    #expect(said.contains("`\(newOneByCommand)`"), "\(said)")
    #expect(said.contains("Where no database of this server was ever at this path"), "\(said)")
    #expect(said.contains(steps + "a-file-that-is-no-database"), "\(said)")
    #expect(opening.isFileAsItWas)
  }
}

/// A start that is refused folds the `-wal` into the file as it closes it, unless another process has the file open or
/// the start is stopped before: then the last rows are in the `-wal` alone, and go with it. The files are taken here as
/// they stand while another connection has them open, which is what is left on the disk where that process is killed.
/// The refusal has nobody move a file whose `-wal` has bytes, but take OneSQLite's steps. This shows what is so where somebody
/// moves it all the same: no row is lost as long as the `-wal` goes with the file, each under the name it has.
@Test func aDatabaseMovedTogetherWithItsLogKeepsTheRowThatIsInTheLogAlone() async throws {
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
    // With no program running, all three moved, and only then a new database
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
