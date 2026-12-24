public import Foundation
public import Logging
import OneSQLite

/// What a note's put gives it and its row holds: a living note's blob, or that it is deleted.
public enum NoteContent: Equatable, Sendable {
  case living(Data)
  case deleted
}

/// A note as the server answers it. On the wire it is `id`, `versions`, `deleted`, `blob` and `updated_at`.
public struct NoteRow: Encodable, Equatable, Sendable {
  public var id: String
  public var versions: SavedVersions
  public var content: NoteContent
  public var updatedAt: Int64

  private enum CodingKeys: String, CodingKey {
    case id, versions, deleted, blob
    case updatedAt = "updated_at"
  }

  /// `blob` is on the wire even when there is none, as null: the app's decoder refuses a row without the key.
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(versions, forKey: .versions)
    switch content {
    case .living(let blob):
      try container.encode(false, forKey: .deleted)
      try container.encode(blob, forKey: .blob)
    case .deleted:
      try container.encode(true, forKey: .deleted)
      try container.encodeNil(forKey: .blob)
    }
    try container.encode(updatedAt, forKey: .updatedAt)
  }
}

/// One page of the notes changed after a `since`, oldest change first.
public struct ChangesPage: Sendable {
  public var notes: [NoteRow]
  /// The `since` of the page after this one: the seq of the last note, or the `since` asked for where none came.
  public var next: Int64
  /// Whether the page ended at a bound (`Store.mostRowsOfAPage`, `Store.mostBytesOfAPage`): the page after it may be empty.
  public var more: Bool
}

/// The keyring's one row.
public struct KeyringRow: Codable, Equatable, Sendable {
  public var version: Int64
  public var blob: Data

  public init(version: Int64, blob: Data) {
    self.version = version
    self.blob = blob
  }
}

/// What a guarded write did: it landed, at `written`, or nothing was written, as `current` stood against it.
public enum WriteResult<Written: Sendable, Current: Sendable>: Sendable {
  case written(Written)
  case conflict(current: Current)
}

public enum StoreError: Error, Equatable {
  /// A live note or a keyring cannot be written without its blob.
  case emptyBlob
  /// Only a living content that has versions can be put back under them.
  case nothingToPutBack
  /// The number of the note's last save, or the one its base has in this epoch, is the largest there is.
  case noNextNumber
  /// The file's schema holds something and the file has no stamp (its `PRAGMA user_version` is 0): a database from before
  /// this server.
  case schemaWithoutStamp(path: String)
  /// The file's `PRAGMA user_version` is another than this build's.
  case formNotRead(stamp: Int64, path: String)
}

extension StoreError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .emptyBlob: "a living note or a keyring was given an empty blob"
    case .nothingToPutBack: "a put back was given no versions, or a deleted note"
    case .noNextNumber: "no number is left for the note's next save"
    case .schemaWithoutStamp(let path):
      "\(path) is not empty and has no form (its PRAGMA user_version is 0), as a database from before this server. This "
        + "server does not read it, and no table and no row in it was changed: first stop the service, as a start between "
        + "two moves mixes this file with the new one, then move the file into another folder, with its -wal and -shm "
        + "where they are there, each under the name it has, and only then start the service, which makes a new, empty "
        + "database"
    case .formNotRead(let stamp, let path):
      stamp > Store.form
        ? "\(path) is of form \(stamp) (its PRAGMA user_version), later than form \(Store.form), the last this server "
          + "reads: no table and no row in it was changed; start the server that wrote it, or a later one"
        : "\(path) has PRAGMA user_version \(stamp), which no server of this repository wrote: no table and no "
          + "row in it was changed; look at what wrote it"
    }
  }
}

/// A row of `notes` that does not read as a note: the page it is on is read for no device until the row is mended. Its
/// words go to the log. Beside the id they may quote a name or a number of `versions`, as the decoder does; a blob is in
/// none, as the database takes a value of its column's type alone and any blob can be read.
struct UnreadableNote: Error, CustomStringConvertible {
  /// The note's id, or how it is told where the id is what cannot be read.
  let note: String
  let column: String
  let cause: any Error

  var description: String {
    "the row of the note \(note) cannot be read, for its column \(column): \(cause)"
  }
}

private struct NoUTF8: Error, CustomStringConvertible {
  var description: String { "it is no UTF-8" }
}

/// Runs `body` over the store on the database at `path`, closed once `body` returns or throws. It is the one way to open a
/// store, so that none is left open: its last saves would be in the `-wal` alone.
nonisolated(nonsending) public func withStore<T: Sendable>(
  path: String, log: Logger, _ body: (Store) async throws -> T
) async throws -> T {
  let store = try await Store(path: path, log: log)
  let value: T
  do {
    value = try await body(store)
  } catch {
    await store.close()
    throw error
  }
  await store.close()
  return value
}

/// The server's database: the notes with their change counter, the revisions written beside each change, and the
/// keyring. Every write is one transaction, so the counter cannot race.
public final class Store: Sendable {
  /// The rows in one page of changes, at most.
  static let mostRowsOfAPage = 500

  /// The bytes that the blobs and versions of a page of changes come to, at most, but where its one row alone has more:
  /// the server holds a page whole, as rows and as JSON, for each request it answers side by side. It comes to 2,097 for
  /// each of a page's most rows, so a page of notes whose blobs and versions have more has fewer rows.
  static let mostBytesOfAPage: Int64 = 1 << 20

  private let database: SQLiteDatabase

  /// The form of the file this build reads and writes, its `PRAGMA user_version`.
  static let form: Int64 = 1

  /// The texts as their bytes: one that is no UTF-8 is then refused where its row is read, which names the note.
  private static let noteColumns: SQL =
    "CAST(id AS BLOB) AS id, CAST(versions AS BLOB) AS versions, deleted, blob, updated_at"

  /// Opens the database at `path`. A file that is not there or has nothing in it is made a new, empty database, which
  /// one line of `log` says; one of another form is refused.
  fileprivate init(path: String, log: Logger) async throws {
    database = try SQLiteDatabase(path: path, file: .madeIfMissing)
    do {
      let started = ContinuousClock.now
      if try await Store.makeNewDatabase(
        ofAnEmptyFile: database, path: path, by: Store.newDatabase)
      {
        let took = Int((ContinuousClock.now - started) / .milliseconds(1))
        log.info("made a new, empty database at \(path) in \(took)ms")
      }
    } catch {
      await database.close()
      throw error
    }
  }

  /// What makes a new database of an empty file: its tables, then its stamp.
  static let newDatabase: [SQL] = [
    """
    CREATE TABLE notes (
      id          TEXT PRIMARY KEY,
      save_number INTEGER NOT NULL CHECK (save_number >= 1),
      versions    TEXT NOT NULL,
      seq         INTEGER NOT NULL UNIQUE,
      deleted     INTEGER NOT NULL CHECK (deleted IN (0, 1)),
      blob        BLOB CHECK (length(blob) > 0),
      updated_at  INTEGER NOT NULL,
      CHECK ((blob IS NULL) = (deleted = 1))
    ) STRICT
    """,
    """
    CREATE TABLE revisions (
      note_id     TEXT NOT NULL,
      save_number INTEGER NOT NULL CHECK (save_number >= 1),
      deleted     INTEGER NOT NULL CHECK (deleted IN (0, 1)),
      blob        BLOB CHECK (length(blob) > 0),
      created_at  INTEGER NOT NULL,
      PRIMARY KEY (note_id, save_number),
      CHECK ((blob IS NULL) = (deleted = 1))
    ) STRICT
    """,
    """
    CREATE TABLE keyring (
      id      INTEGER PRIMARY KEY CHECK (id = 1),
      version INTEGER NOT NULL,
      blob    BLOB NOT NULL
    ) STRICT
    """,
    "PRAGMA user_version = \(literal: form)",
  ]

  /// Runs `statements` on a file with no stamp and nothing in its schema, all in one transaction. Returns whether it did:
  /// false where the file is of this form already.
  static func makeNewDatabase(
    ofAnEmptyFile database: SQLiteDatabase, path: String, by statements: [SQL]
  ) async throws -> Bool {
    try await database.write { tx in
      guard let stamp: Int64 = try tx.value("PRAGMA user_version") else {
        fatalError("the stamp of \(path) was read from no row")
      }
      guard stamp != form else { return false }
      guard stamp == 0 else { throw StoreError.formNotRead(stamp: stamp, path: path) }
      guard let objects: Int64 = try tx.value("SELECT count(*) FROM sqlite_schema") else {
        fatalError("what is in the schema of \(path) was read from no row")
      }
      guard objects == 0 else { throw StoreError.schemaWithoutStamp(path: path) }
      for statement in statements { try tx.execute(statement) }
      return true
    }
  }

  /// Closes the database: returns once its file is closed and its log file gone, and every later call throws.
  fileprivate func close() async {
    await database.close()
  }

  /// The page of the notes changed after `since`: it ends at a page's bound of rows or of bytes, whichever comes first,
  /// and has one row at least where there is one.
  public func changes(since: Int64) async throws -> ChangesPage {
    try await database.read { tx in
      // The sizes first, for which SQLite reads no blob: a row past the bound is never in memory
      let sizes = try tx.rows(
        """
        SELECT seq, octet_length(versions) + COALESCE(octet_length(blob), 0) AS bytes FROM notes
          WHERE seq > \(since) ORDER BY seq LIMIT \(Store.mostRowsOfAPage)
        """)
      var last = since
      var rows = 0
      var bytes: Int64 = 0
      for size in sizes {
        bytes += try size["bytes"]
        guard rows == 0 || bytes <= Store.mostBytesOfAPage else { break }
        last = try size["seq"]
        rows += 1
      }
      let notes = try tx.rows(
        "SELECT \(sql: Store.noteColumns) FROM notes WHERE seq > \(since) AND seq <= \(last) ORDER BY seq"
      ).map(Store.readNote)
      return ChangesPage(
        notes: notes, next: last, more: rows < sizes.count || rows == Store.mostRowsOfAPage)
    }
  }

  /// Writes the note, made from `base`, when there is no row or `base` covers the row's versions. Its versions are then
  /// `base` with its number under `epoch`, or, `sameAsBase`, `base` alone: the very version `base` names, put back.
  public func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: Epoch,
    now: Int64
  ) async throws -> WriteResult<SavedVersions, NoteRow> {
    guard content != .living(Data()) else { throw StoreError.emptyBlob }
    guard !sameAsBase || (!base.isEmpty && content != .deleted) else {
      throw StoreError.nothingToPutBack
    }
    let (deleted, blob) = Store.columns(of: content)
    return try await database.write { tx in
      let stored = try tx.row(
        "SELECT save_number, \(sql: Store.noteColumns) FROM notes WHERE id = \(id)")
      if let current = try stored.map(Store.readNote), !base.covers(current.versions) {
        return .conflict(current: current)
      }
      let lastSaveNumber: Int64 = try stored.map { try $0["save_number"] } ?? 0
      guard let saveNumber = base.nextNumber(over: lastSaveNumber, under: epoch) else {
        throw StoreError.noNextNumber
      }
      let versions = sameAsBase ? base : base.saved(under: epoch, as: saveNumber)
      // COALESCE answers a row for an empty table too
      guard let seq: Int64 = try tx.value("SELECT COALESCE(MAX(seq), 0) + 1 FROM notes") else {
        fatalError("the next seq was read from no row")
      }
      try tx.execute(
        """
        INSERT INTO notes (id, save_number, versions, seq, deleted, blob, updated_at)
          VALUES (\(id), \(saveNumber), \(versions.json), \(seq), \(deleted), \(blob), \(now))
          ON CONFLICT(id) DO UPDATE SET save_number = excluded.save_number,
            versions = excluded.versions, seq = excluded.seq, deleted = excluded.deleted,
            blob = excluded.blob, updated_at = excluded.updated_at
        """)
      try tx.execute(
        """
        INSERT INTO revisions (note_id, save_number, deleted, blob, created_at)
          VALUES (\(id), \(saveNumber), \(deleted), \(blob), \(now))
        """)
      return .written(versions)
    }
  }

  /// The keyring, or nil before the first setup.
  public func keyring() async throws -> KeyringRow? {
    try await database.read { tx in try Store.keyring(in: tx) }
  }

  /// Writes the keyring at the next version when the stored one is at `base`.
  public func putKeyring(base: Int64, blob: Data) async throws
    -> WriteResult<Int64, KeyringRow?>
  {
    guard !blob.isEmpty else { throw StoreError.emptyBlob }
    return try await database.write { tx in
      let stored = try Store.keyring(in: tx)
      guard base == stored?.version ?? 0 else { return .conflict(current: stored) }
      let version = base + 1
      try tx.execute(
        """
        INSERT INTO keyring (id, version, blob) VALUES (1, \(version), \(blob))
          ON CONFLICT(id) DO UPDATE SET version = excluded.version, blob = excluded.blob
        """)
      return .written(version)
    }
  }

  /// The columns `deleted` and `blob` of a note with `content`.
  private static func columns(of content: NoteContent) -> (deleted: Bool, blob: Data?) {
    switch content {
    case .living(let blob): (false, blob)
    case .deleted: (true, nil)
    }
  }

  private static func readNote(_ row: SQLiteRow) throws -> NoteRow {
    let idBytes: Data = try row["id"]
    guard let id = String(validating: idBytes, as: UTF8.self) else {
      let hex = idBytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
      throw UnreadableNote(note: "whose id has the bytes \(hex)", column: "id", cause: NoUTF8())
    }
    func column<Value>(
      _ name: String, _ read: (_ name: String) throws -> Value
    ) throws(UnreadableNote) -> Value {
      do {
        return try read(name)
      } catch {
        throw UnreadableNote(note: id, column: name, cause: error)
      }
    }
    let versions = try column("versions") { name in
      try JSONDecoder().decode(SavedVersions.self, from: row[name])
    }
    let deleted: Bool = try column("deleted") { try row[$0] }
    let content: NoteContent = deleted ? .deleted : .living(try column("blob") { try row[$0] })
    let updatedAt: Int64 = try column("updated_at") { try row[$0] }
    return NoteRow(id: id, versions: versions, content: content, updatedAt: updatedAt)
  }

  private static func keyring(in tx: SQLiteReadTx) throws -> KeyringRow? {
    try tx.row("SELECT version, blob FROM keyring WHERE id = 1").map { row in
      let version: Int64 = try row["version"]
      let blob: Data = try row["blob"]
      return KeyringRow(version: version, blob: blob)
    }
  }
}
