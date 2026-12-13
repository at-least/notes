import Foundation
import OneDB

/// A note as the server keeps it. On the wire it is `id`, `version`, `deleted`, `blob` and `updated_at`; `seq` is the
/// server's own and stays here.
public struct NoteRow: Codable, Equatable, Sendable {
    public var id: String
    public var version: Int64
    public var seq: Int64 = 0
    public var deleted: Bool
    public var blob: Data?
    public var updatedAt: Int64

    private enum CodingKeys: String, CodingKey {
        case id, version, deleted, blob
        case updatedAt = "updated_at"
    }

    /// `blob` is on the wire even when there is none, as null: the app's decoder refuses a row without the key.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(version, forKey: .version)
        try container.encode(deleted, forKey: .deleted)
        try container.encode(blob, forKey: .blob)
        try container.encode(updatedAt, forKey: .updatedAt)
    }

    public init(id: String, version: Int64, seq: Int64 = 0, deleted: Bool, blob: Data?, updatedAt: Int64) {
        self.id = id
        self.version = version
        self.seq = seq
        self.deleted = deleted
        self.blob = blob
        self.updatedAt = updatedAt
    }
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

/// What a write with a base version did: the version it wrote, or the row that stood against it.
public struct PutResult<Row: Sendable>: Sendable {
    public var version: Int64
    public var conflict: Bool
    public var current: Row?

    /// The write landed, at `version`.
    public static func written(_ version: Int64) -> PutResult<Row> {
        PutResult(version: version, conflict: false, current: nil)
    }

    /// Nothing was written: `current` is the row that stood (none, when there was no row).
    public static func conflicts(_ current: Row?) -> PutResult<Row> {
        PutResult(version: 0, conflict: true, current: current)
    }
}

public enum StoreError: Error, Equatable {
    /// A live note or a keyring cannot be written without its blob.
    case emptyBlob
}

/// The server's database: the notes with their change counter, the revisions written beside each change, and the
/// keyring. Every write is one transaction, so the counter cannot race.
public final class Store: Sendable {
    /// Rows in one page of changes.
    public static let changesPageSize: Int64 = 500

    private let database: SQLiteDatabase

    private static let noteColumns: SQL = "id, version, seq, deleted, blob, updated_at"

    /// Opens the database at `path`, making it and its tables when they are not there.
    public init(path: String) async throws {
        database = try SQLiteDatabase(path: path, file: .madeIfMissing)
        try await database.write { tx in
            try tx.execute(
                """
                CREATE TABLE IF NOT EXISTS notes (
                  id         TEXT PRIMARY KEY,
                  version    INTEGER NOT NULL,
                  seq        INTEGER NOT NULL UNIQUE,
                  deleted    INTEGER NOT NULL,
                  blob       BLOB,
                  updated_at INTEGER NOT NULL
                )
                """)
            try tx.execute(
                """
                CREATE TABLE IF NOT EXISTS revisions (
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
                CREATE TABLE IF NOT EXISTS keyring (
                  id      INTEGER PRIMARY KEY CHECK (id = 1),
                  version INTEGER NOT NULL,
                  blob    BLOB NOT NULL
                )
                """)
        }
    }

    /// Closes the database: returns once its file is closed and its log file gone, and every later call throws.
    public func close() async {
        await database.close()
    }

    /// The rows changed after `since`, oldest first, at most one page.
    public func changes(since: Int64) async throws -> [NoteRow] {
        try await database.read { tx in
            try tx.rows(
                "SELECT \(sql: Store.noteColumns) FROM notes WHERE seq > \(since) ORDER BY seq LIMIT \(Store.changesPageSize)"
            ).map(Store.readNote)
        }
    }

    /// Writes a live note at the next version when the stored one is at `base`.
    public func putNote(id: String, base: Int64, blob: Data, now: Int64) async throws -> PutResult<NoteRow> {
        guard !blob.isEmpty else { throw StoreError.emptyBlob }
        return try await writeNote(id: id, base: base, deleted: false, blob: blob, now: now)
    }

    /// Writes the note's tombstone at the next version when the stored one is at `base`.
    public func deleteNote(id: String, base: Int64, now: Int64) async throws -> PutResult<NoteRow> {
        try await writeNote(id: id, base: base, deleted: true, blob: nil, now: now)
    }

    private func writeNote(
        id: String, base: Int64, deleted: Bool, blob: Data?, now: Int64
    ) async throws -> PutResult<NoteRow> {
        try await database.write { tx in
            let stored = try Store.note(id, in: tx)
            guard base == stored?.version ?? 0 else { return .conflicts(stored) }
            let version = base + 1
            // COALESCE answers a row for an empty table too
            guard let seq: Int64 = try tx.value("SELECT COALESCE(MAX(seq), 0) + 1 FROM notes") else {
                preconditionFailure("the next seq was read from no row")
            }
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
            return .written(version)
        }
    }

    /// The keyring, or nil before the first setup.
    public func keyring() async throws -> KeyringRow? {
        try await database.read { tx in try Store.keyring(in: tx) }
    }

    /// Writes the keyring at the next version when the stored one is at `base`.
    public func putKeyring(base: Int64, blob: Data) async throws -> PutResult<KeyringRow> {
        guard !blob.isEmpty else { throw StoreError.emptyBlob }
        return try await database.write { tx in
            let stored = try Store.keyring(in: tx)
            guard base == stored?.version ?? 0 else { return .conflicts(stored) }
            let version = base + 1
            try tx.execute(
                """
                INSERT INTO keyring (id, version, blob) VALUES (1, \(version), \(blob))
                  ON CONFLICT(id) DO UPDATE SET version = excluded.version, blob = excluded.blob
                """)
            return .written(version)
        }
    }

    private static func note(_ id: String, in tx: SQLiteReadTx) throws -> NoteRow? {
        try tx.row("SELECT \(sql: noteColumns) FROM notes WHERE id = \(id)").map(readNote)
    }

    private static func readNote(_ row: SQLiteRow) throws -> NoteRow {
        let id: String = try row["id"]
        let version: Int64 = try row["version"]
        let seq: Int64 = try row["seq"]
        let deleted: Bool = try row["deleted"]
        let blob: Data? = try row["blob"]
        let updatedAt: Int64 = try row["updated_at"]
        return NoteRow(id: id, version: version, seq: seq, deleted: deleted, blob: blob, updatedAt: updatedAt)
    }

    private static func keyring(in tx: SQLiteReadTx) throws -> KeyringRow? {
        try tx.row("SELECT version, blob FROM keyring WHERE id = 1").map { row in
            let version: Int64 = try row["version"]
            let blob: Data = try row["blob"]
            return KeyringRow(version: version, blob: blob)
        }
    }
}
