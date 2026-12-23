import Foundation
import Logging
import NotesStore
import OneSQLite
import ServerTestSupport
import Testing

private let noteA = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
private let noteB = "0b79ec50-2222-4fbd-8654-4566a6b1a222"
private let noteC = "0b79ec50-3333-4fbd-8654-4566a6b1a333"

/// The schema's text as the server wrote it before notes had versions, with no stamp. Backups hold such files, so it
/// never changes.
private let schemaOfTheFormBefore: [SQL] = [
  """
  CREATE TABLE IF NOT EXISTS notes (
    id         TEXT PRIMARY KEY,
    version    INTEGER NOT NULL,
    seq        INTEGER NOT NULL UNIQUE,
    deleted    INTEGER NOT NULL,
    blob       BLOB,
    updated_at INTEGER NOT NULL
  )
  """,
  """
  CREATE TABLE IF NOT EXISTS revisions (
    note_id    TEXT NOT NULL,
    version    INTEGER NOT NULL,
    deleted    INTEGER NOT NULL,
    blob       BLOB,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (note_id, version)
  )
  """,
  """
  CREATE TABLE IF NOT EXISTS keyring (
    id      INTEGER PRIMARY KEY CHECK (id = 1),
    version INTEGER NOT NULL,
    blob    BLOB NOT NULL
  )
  """,
]

/// A note's write as the server of the form before made it.
private func writeAsTheFormBefore(
  _ tx: SQLiteWriteTx, id: String, version: Int64, seq: Int64, blob: Data?, now: Int64
) throws {
  let deleted = blob == nil
  try tx.execute(
    """
    INSERT INTO notes (id, version, seq, deleted, blob, updated_at)
      VALUES (\(id), \(version), \(seq), \(deleted), \(blob), \(now))
      ON CONFLICT(id) DO UPDATE SET version = excluded.version, seq = excluded.seq,
        deleted = excluded.deleted, blob = excluded.blob, updated_at = excluded.updated_at
    """)
  try tx.execute(
    """
    INSERT INTO revisions (note_id, version, deleted, blob, created_at)
      VALUES (\(id), \(version), \(deleted), \(blob), \(now))
    """)
}

/// Runs `body` over a connection of the test's own to the file at `path`, closed after it.
@discardableResult
private func withDatabase<T>(
  _ path: String, _ file: SQLiteFile = .mustExist, _ body: (SQLiteDatabase) async throws -> T
) async throws -> T {
  let database = try SQLiteDatabase(path: path, file: file)
  do {
    let value = try await body(database)
    await database.close()
    return value
  } catch {
    await database.close()
    throw error
  }
}

/// A file of the form before at `path`, copied while its server had it open: three notes (A living, at its third
/// version; B deleted; C living), changed last in the order B, A, C, and a keyring at its second version. All that came
/// after B's delete is in the `-wal` alone.
private func makeFileOfTheFormBefore(at path: String, in folder: URL) async throws {
  let source = folder.appendingPathComponent("source.db").path
  try await withDatabase(source, .mustBeNew) { database in
    try await database.write { tx in
      for statement in schemaOfTheFormBefore { try tx.execute(statement) }
      try writeAsTheFormBefore(tx, id: noteA, version: 1, seq: 1, blob: Data("A1".utf8), now: 1001)
      try writeAsTheFormBefore(tx, id: noteB, version: 1, seq: 2, blob: Data("B1".utf8), now: 1002)
      try writeAsTheFormBefore(tx, id: noteA, version: 2, seq: 3, blob: Data("A2".utf8), now: 1003)
      try writeAsTheFormBefore(tx, id: noteB, version: 2, seq: 4, blob: nil, now: 1004)
    }
    try await database.emptyWriteAheadLog()
    try await database.write { tx in
      try writeAsTheFormBefore(tx, id: noteA, version: 3, seq: 5, blob: Data("A3".utf8), now: 1005)
      try writeAsTheFormBefore(tx, id: noteC, version: 1, seq: 6, blob: Data("C1".utf8), now: 1006)
      try tx.execute("INSERT INTO keyring (id, version, blob) VALUES (1, 2, \(Data("K2".utf8)))")
    }
    for suffix in ["", "-wal", "-shm"] {
      try FileManager.default.copyItem(atPath: source + suffix, toPath: path + suffix)
    }
  }
}

/// Everything the file holds: its stamp, its schema's text and every row of its three tables.
private func contents(of path: String) async throws -> [String] {
  try await withDatabase(path) { database in
    try await database.read { tx in
      let stamp: Int64 = try tx.value("PRAGMA user_version") ?? -1
      let schema: [String] = try tx.values(
        "SELECT name || ': ' || coalesce(sql, '') FROM sqlite_schema ORDER BY name")
      let rows = try ["notes", "revisions", "keyring"].flatMap { table in
        try tx.rows("SELECT * FROM \(identifier: table) ORDER BY 1, 2").map { "\(table) \($0)" }
      }
      return ["stamp \(stamp)"] + schema + rows
    }
  }
}

@Test func aFileOfTheFormBeforeIsConvertedAsItIsOpened() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeFileOfTheFormBefore(at: path, in: folder)
    let mainFileAlone = folder.appendingPathComponent("alone.db").path
    try FileManager.default.copyItem(atPath: path, toPath: mainFileAlone)
    let versionsWithoutTheLog: [Int64] = try await withDatabase(mainFileAlone) { database in
      try await database.read { tx in try tx.values("SELECT version FROM notes ORDER BY id") }
    }
    try #require(versionsWithoutTheLog == [2, 2], "the -wal was to hold A's third version and C")

    let lines = KeptLines()
    try await withStore(at: path, log: lines.logger(from: .info)) { store in
      let logged = lines.take()
      #expect(logged.count == 1, "\(logged)")
      #expect(
        logged.first?.hasPrefix("converted \(path) to form 2: 3 notes in ") == true, "\(logged)")

      let page = try await store.changes(since: 0)
      #expect(page.notes.map(\.id) == [noteB, noteA, noteC], "the order of the changes")
      #expect(page.next == 6)
      #expect(
        page.notes.map(\.versions.json) == [#"{"first":2}"#, #"{"first":3}"#, #"{"first":1}"#])
      #expect(
        page.notes.map(\.content) == [.deleted, .living(Data("A3".utf8)), .living(Data("C1".utf8))])
      #expect(page.notes.map(\.updatedAt) == [1004, 1005, 1006])
      #expect(try await store.changes(since: 4).notes.map(\.id) == [noteA, noteC])
      #expect(try await store.keyring() == KeyringRow(version: 2, blob: Data("K2".utf8)))

      // The next save goes on from the note's own count, past the revisions that came with the file
      let saved = try await store.putNote(
        id: noteA, base: page.notes[1].versions, sameAsBase: false,
        content: .living(Data("A4".utf8)), epoch: "e", now: 1007)
      guard case .written(let versions) = saved else {
        Issue.record("a save from the converted row's versions: \(saved)")
        return
      }
      #expect(versions.json == #"{"e":4,"first":3}"#)
    }

    let revisions: [String] = try await withDatabase(path) { database in
      try await database.read { tx in
        try tx.values(
          "SELECT note_id || ' ' || version || ' ' || deleted || ' ' || coalesce(CAST(blob AS TEXT), 'none') || ' ' || created_at FROM revisions ORDER BY created_at"
        )
      }
    }
    #expect(
      revisions == [
        "\(noteA) 1 0 A1 1001", "\(noteB) 1 0 B1 1002", "\(noteA) 2 0 A2 1003",
        "\(noteB) 2 1 none 1004", "\(noteA) 3 0 A3 1005", "\(noteC) 1 0 C1 1006",
        "\(noteA) 4 0 A4 1007",
      ])
  }
}

@Test func aConvertedFileIsOpenedAgainAsItStandsAndIsAsANewOne() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeFileOfTheFormBefore(at: path, in: folder)
    try await withStore(at: path) { _ in }
    let converted = try await contents(of: path)
    #expect(converted.first == "stamp 2")

    let lines = KeptLines()
    try await withStore(at: path, log: lines.logger(from: .trace)) { _ in }
    #expect(lines.take().isEmpty, "a converted file was converted again, or said to be new")
    #expect(try await contents(of: path) == converted)

    let new = folder.appendingPathComponent("new.db").path
    try await withStore(at: new) { _ in }
    let made = try await contents(of: new)
    let isRow = { (line: String) in
      ["notes ", "revisions ", "keyring "].contains { line.hasPrefix($0) }
    }
    #expect(
      converted.filter { !isRow($0) } == made, "a converted file is not laid out as a new one")
  }
}

/// A backup's copy put under another name shows by it: that server answers, and has no notes.
@Test func aStartThatMakesANewDatabaseSaysSoInOneLineWithItsPath() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let lines = KeptLines()
    try await withStore(at: path, log: lines.logger(from: .trace)) { _ in }
    let logged = lines.take()
    #expect(logged.count == 1, "\(logged)")
    #expect(
      logged.first?.hasPrefix("made a new, empty database at \(path) in ") == true, "\(logged)")
    try await withStore(at: path, log: lines.logger(from: .trace)) { _ in }
    #expect(lines.take().isEmpty, "a file that was there already was said to be new")
  }
}

/// A row of another table that refers to a note refuses the drop of the table converted from, which comes once the new
/// one is made and filled.
@Test func aConversionThatFailsHalfWayLeavesTheFileAsItWas() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeFileOfTheFormBefore(at: path, in: folder)
    try await withDatabase(path) { database in
      try await database.write { tx in
        try tx.execute("CREATE TABLE refers (note TEXT NOT NULL REFERENCES notes(id))")
        try tx.execute("INSERT INTO refers VALUES (\(noteA))")
      }
    }
    let before = try await contents(of: path)
    #expect(before.first == "stamp 0")
    do {
      try await withStore(at: path) { _ in Issue.record("the store opened") }
    } catch {
      #expect("\(error)".contains("DROP TABLE notes_before"), "it failed elsewhere: \(error)")
      #expect("\(error)".hasPrefix("converting \(path) to form 2 failed"), "\(error)")
    }
    #expect(try await contents(of: path) == before)

    // Once what refused it is gone the same file is converted
    try await withDatabase(path) { database in
      try await database.write { tx in try tx.execute("DROP TABLE refers") }
    }
    try await withStore(at: path) { store async throws in
      #expect(try await store.changes(since: 0).notes.count == 3)
    }
  }
}

@Test func aFileOfAFormThisServerDoesNotReadIsRefused() async throws {
  try await withTemporaryFolder { folder in
    for (stamp, words) in [
      (Int64(3), "later than form 2, the last this server reads"),
      (1, "no server of this repository wrote"),
    ] {
      let path = folder.appendingPathComponent("notes-\(stamp).db").path
      try await makeFileOfTheFormBefore(at: path, in: folder)
      try await withDatabase(path) { database in
        try await database.write { tx in try tx.execute("PRAGMA user_version = \(literal: stamp)") }
      }
      let before = try await contents(of: path)
      do {
        try await withStore(at: path) { _ in Issue.record("a file stamped \(stamp) was opened") }
      } catch {
        #expect("\(error)".contains(words), "\(error)")
        #expect("\(error)".contains(path), "\(error)")
      }
      #expect(try await contents(of: path) == before)
      try FileManager.default.removeItem(at: folder.appendingPathComponent("source.db"))
    }
  }
}

/// `versions` has no default: a server of the form before that is started on this file by mistake writes no note.
@Test func theServerOfTheFormBeforeWritesNoNoteIntoAFileOfThisForm() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await withStore(at: path) { store in
      _ = try await store.putNote(
        id: noteB, base: .none, sameAsBase: false, content: .living(Data("B1".utf8)), epoch: "e",
        now: 1000)
    }
    let before = try await contents(of: path)
    try await withDatabase(path) { database in
      for (id, version) in [(noteA, Int64(1)), (noteB, 2)] {
        do {
          try await database.write { tx in
            for statement in schemaOfTheFormBefore { try tx.execute(statement) }
            try writeAsTheFormBefore(
              tx, id: id, version: version, seq: 2, blob: Data("old".utf8), now: 1001)
          }
          Issue.record("version \(version) of \(id) was written")
        } catch {
          #expect("\(error)".contains("NOT NULL constraint failed: notes.versions"), "\(error)")
        }
      }
    }
    #expect(try await contents(of: path) == before)
  }
}
