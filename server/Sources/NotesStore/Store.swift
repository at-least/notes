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
  /// The note's count, or the number its base has in this epoch, is the largest there is.
  case noNextNumber
  /// The file's `PRAGMA user_version` is one this build neither reads nor converts.
  case formNotRead(stamp: Int64, path: String)
  case notConverted(path: String, cause: String)
}

extension StoreError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .emptyBlob: "a living note or a keyring was given an empty blob"
    case .nothingToPutBack: "a put back was given no versions, or a deleted note"
    case .noNextNumber: "no number is left for the note's next version"
    case .formNotRead(let stamp, let path):
      stamp > Store.form
        ? "\(path) is of form \(stamp) (its PRAGMA user_version), later than form \(Store.form), the last this server "
          + "reads: nothing in it was changed; start the server that wrote it, or a later one"
        : "\(path) has PRAGMA user_version \(stamp), which no server of this repository wrote: nothing in it was "
          + "changed; look at what wrote it"
    case .notConverted(let path, let cause):
      "converting \(path) to form \(Store.form) failed, and the file is as it was: \(cause)"
    }
  }
}

/// The server's database: the notes with their change counter, the revisions written beside each change, and the
/// keyring. Every write is one transaction, so the counter cannot race.
public final class Store: Sendable {
  /// Rows in one page of changes.
  static let changesPageSize: Int64 = 500

  private let database: SQLiteDatabase

  /// The form of the file this build writes, its `PRAGMA user_version`. The form before it has no stamp.
  static let form: Int64 = 2

  private static let noteColumns: SQL = "id, versions, deleted, blob, updated_at"

  /// What the opening of the database did to its file.
  private enum Opening {
    case asItStood
    case made
    case converted(notes: Int)
  }

  /// Opens the database at `path`, making it and its tables when they are not there. A file of the form before is
  /// converted. One line of `log` says that it did either.
  public init(path: String, log: Logger) async throws {
    database = try SQLiteDatabase(path: path, file: .madeIfMissing)
    do {
      let started = ContinuousClock.now
      let opening = try await Store.bringToForm(database, path: path)
      let took = Int((ContinuousClock.now - started) / .milliseconds(1))
      switch opening {
      case .asItStood: break
      case .made: log.info("made a new, empty database at \(path) in \(took)ms")
      case .converted(let notes):
        log.info("converted \(path) to form \(Store.form): \(notes) notes in \(took)ms")
      }
    } catch {
      await database.close()
      throw error
    }
  }

  /// Makes the tables of a new file, or converts a file of the form before, in one transaction with the stamp.
  private static func bringToForm(_ database: SQLiteDatabase, path: String) async throws -> Opening
  {
    try await database.write { tx in
      let stamp: Int64 = try tx.value("PRAGMA user_version") ?? 0
      guard stamp != form else { return .asItStood }
      guard stamp == 0 else { throw StoreError.formNotRead(stamp: stamp, path: path) }
      let holdsNotes =
        try tx.value(
          "SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'notes')")
        ?? false
      let opening: Opening
      if holdsNotes {
        do {
          opening = .converted(notes: try convertNotes(in: tx))
        } catch {
          throw StoreError.notConverted(path: path, cause: String(describing: error))
        }
      } else {
        try makeNotes(in: tx)
        try makeRevisionsAndKeyring(in: tx)
        opening = .made
      }
      try tx.execute("PRAGMA user_version = \(literal: form)")
      return opening
    }
  }

  /// It stays for as long as a backup of the form before does.
  private static func convertNotes(in tx: SQLiteWriteTx) throws -> Int {
    try tx.execute("ALTER TABLE notes RENAME TO notes_before")
    try makeNotes(in: tx)
    let converted = try tx.execute(
      """
      INSERT INTO notes (id, version, versions, seq, deleted, blob, updated_at)
        SELECT id, version, json_object('first', version), seq, deleted, blob, updated_at
          FROM notes_before
      """)
    try tx.execute("DROP TABLE notes_before")
    return converted
  }

  /// `versions` has no default on purpose (PLAN.md, Schema).
  private static func makeNotes(in tx: SQLiteWriteTx) throws {
    try tx.execute(
      """
      CREATE TABLE notes (
        id         TEXT PRIMARY KEY,
        version    INTEGER NOT NULL,
        versions   TEXT NOT NULL,
        seq        INTEGER NOT NULL UNIQUE,
        deleted    INTEGER NOT NULL,
        blob       BLOB,
        updated_at INTEGER NOT NULL
      )
      """)
  }

  private static func makeRevisionsAndKeyring(in tx: SQLiteWriteTx) throws {
    try tx.execute(
      """
      CREATE TABLE revisions (
        note_id    TEXT NOT NULL,
        version    INTEGER NOT NULL,
        deleted    INTEGER NOT NULL,
        blob       BLOB,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (note_id, version)
      )
      """)
    try tx.execute(
      """
      CREATE TABLE keyring (
        id      INTEGER PRIMARY KEY CHECK (id = 1),
        version INTEGER NOT NULL,
        blob    BLOB NOT NULL
      )
      """)
  }

  /// Closes the database: returns once its file is closed and its log file gone, and every later call throws.
  public func close() async {
    await database.close()
  }

  /// The page of the notes changed after `since`.
  public func changes(since: Int64) async throws -> ChangesPage {
    try await database.read { tx in
      let rows = try tx.rows(
        "SELECT \(sql: Store.noteColumns), seq FROM notes WHERE seq > \(since) ORDER BY seq LIMIT \(Store.changesPageSize)"
      )
      return ChangesPage(
        notes: try rows.map(Store.readNote), next: try rows.last.map { try $0["seq"] } ?? since,
        more: rows.count == Int(Store.changesPageSize))
    }
  }

  /// Writes the note, made from `base`, when there is no row or `base` covers the row's versions. Its versions are then
  /// `base` with its number under `epoch`, or, `sameAsBase`, `base` alone: the very version `base` names, put back.
  public func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String,
    now: Int64
  ) async throws -> WriteResult<SavedVersions, NoteRow> {
    guard content != .living(Data()) else { throw StoreError.emptyBlob }
    guard !sameAsBase || (!base.isEmpty && content != .deleted) else {
      throw StoreError.nothingToPutBack
    }
    let (deleted, blob) = Store.columns(of: content)
    return try await database.write { tx in
      let stored = try tx.row(
        "SELECT version, \(sql: Store.noteColumns) FROM notes WHERE id = \(id)")
      if let current = try stored.map(Store.readNote), !base.covers(current.versions) {
        return .conflict(current: current)
      }
      let storedVersion: Int64 = try stored.map { try $0["version"] } ?? 0
      guard let version = base.nextNumber(over: storedVersion, under: epoch) else {
        throw StoreError.noNextNumber
      }
      let versions = sameAsBase ? base : base.saved(under: epoch, as: version)
      // COALESCE answers a row for an empty table too
      guard let seq: Int64 = try tx.value("SELECT COALESCE(MAX(seq), 0) + 1 FROM notes") else {
        fatalError("the next seq was read from no row")
      }
      try tx.execute(
        """
        INSERT INTO notes (id, version, versions, seq, deleted, blob, updated_at)
          VALUES (\(id), \(version), \(versions.json), \(seq), \(deleted), \(blob), \(now))
          ON CONFLICT(id) DO UPDATE SET version = excluded.version, versions = excluded.versions,
            seq = excluded.seq, deleted = excluded.deleted, blob = excluded.blob,
            updated_at = excluded.updated_at
        """)
      try tx.execute(
        """
        INSERT INTO revisions (note_id, version, deleted, blob, created_at)
          VALUES (\(id), \(version), \(deleted), \(blob), \(now))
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
    let id: String = try row["id"]
    let versionsJSON: String = try row["versions"]
    let deleted: Bool = try row["deleted"]
    let updatedAt: Int64 = try row["updated_at"]
    let content: NoteContent = deleted ? .deleted : .living(try row["blob"])
    let versions = try JSONDecoder().decode(SavedVersions.self, from: Data(versionsJSON.utf8))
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
