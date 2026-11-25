import Foundation
import NotesCrypto
import SQLite3

enum LocalStoreError: Error {
    case sqlite(String)
    /// An editor-facing call named a row that does not exist.
    case unexpectedState(String)
}

// -1 is SQLITE_TRANSIENT: SQLite copies the bound bytes before returning.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
    sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
}

private func bindInt(_ stmt: OpaquePointer, _ index: Int32, _ value: Int) {
    sqlite3_bind_int64(stmt, index, Int64(value))
}

private func bindBlob(_ stmt: OpaquePointer, _ index: Int32, _ value: Data) {
    // SQLITE_TRANSIENT copies the bytes before returning, so the source
    // buffer does not need to outlive this call.
    _ = value.withUnsafeBytes { buffer in
        sqlite3_bind_blob(stmt, index, buffer.baseAddress, Int32(value.count), sqliteTransient)
    }
}

private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
    String(cString: sqlite3_column_text(stmt, index))
}

private func columnTextOrNil(_ stmt: OpaquePointer, _ index: Int32) -> String? {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
    return columnText(stmt, index)
}

private func columnBlobOrNil(_ stmt: OpaquePointer, _ index: Int32) -> Data? {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
    guard let bytes = sqlite3_column_blob(stmt, index) else { return Data() }
    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, index)))
}

private func columnInt(_ stmt: OpaquePointer, _ index: Int32) -> Int {
    Int(sqlite3_column_int64(stmt, index))
}

/// One note as the client keeps it. `isDirty` means an accepted upload has
/// not caught up with the last local edit.
public struct Note: Identifiable, Sendable, Equatable {
    public let id: String
    /// The plaintext; nil exactly while the note is locked, so no plaintext
    /// of a locked note ever persists.
    public let text: String?
    public let updatedAt: Int
    /// While locked, the stored blob (NotesCrypto locked-note format, byte
    /// 0x02); nil when unlocked. Sync uploads it verbatim.
    public let blob: Data?
    public let isLocked: Bool

    public var isDirty: Bool { localRev > syncedRev }

    let deleted: Bool
    let baseVersion: Int
    let localRev: Int
    let syncedRev: Int

    /// locked=1 ⇔ text IS NULL AND blob IS NOT NULL; locked=0 ⇔ text NOT NULL
    /// AND blob IS NULL. A violation is a store bug, not input to recover
    /// from, so it crashes here instead of falling back.
    init(
        id: String, text: String?, deleted: Bool, baseVersion: Int, localRev: Int, syncedRev: Int,
        updatedAt: Int, isLocked: Bool, blob: Data?
    ) {
        precondition(
            isLocked == (text == nil) && isLocked == (blob != nil),
            "locked flag and text/blob pairing disagree for note \(id)"
        )
        if let blob {
            precondition(
                NotesCrypto.blobIsLockedNote(blob),
                "locked note \(id) has a blob without the 0x02 format byte"
            )
        }
        self.id = id
        self.text = text
        self.deleted = deleted
        self.baseVersion = baseVersion
        self.localRev = localRev
        self.syncedRev = syncedRev
        self.updatedAt = updatedAt
        self.isLocked = isLocked
        self.blob = blob
    }
}

/// One SQLite connection. @unchecked because OpaquePointer is not Sendable;
/// the handle is opened with SQLITE_OPEN_FULLMUTEX, which serializes access
/// to it, so sharing it across threads is safe.
private struct Connection: @unchecked Sendable {
    let handle: OpaquePointer
}

/// The local SQLite store. Writes made by sync on existing rows must use the
/// compare-and-set helpers that check localRev; every other caller uses the
/// editor-facing API.
public final class LocalStore: Sendable {
    private static let noteColumns = "id, text, deleted, base_version, local_rev, synced_rev, updated_at, locked, blob"

    private let db: Connection

    public init(path: URL) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path.path, &db, flags, nil) == SQLITE_OK, let opened = db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close_v2(db)
            throw LocalStoreError.sqlite("open \(path.path): \(message)")
        }
        self.db = Connection(handle: opened)
        try exec("PRAGMA journal_mode = WAL")
        try exec("PRAGMA busy_timeout = 5000")
        try exec(
            """
            CREATE TABLE IF NOT EXISTS notes (
              id           TEXT PRIMARY KEY,
              text         TEXT,
              deleted      INTEGER NOT NULL,
              base_version INTEGER NOT NULL,
              local_rev    INTEGER NOT NULL,
              synced_rev   INTEGER NOT NULL,
              updated_at   INTEGER NOT NULL,
              locked       INTEGER NOT NULL DEFAULT 0,
              blob         BLOB
            );
            CREATE TABLE IF NOT EXISTS sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            """)
        // Databases created before per-note locking lack the last two
        // columns. There is no version table by design, so both ALTERs run
        // on every open and the duplicate-column error is the expected
        // no-op; any other error still throws.
        for column in ["locked INTEGER NOT NULL DEFAULT 0", "blob BLOB"] {
            do {
                try exec("ALTER TABLE notes ADD COLUMN \(column)")
            } catch let error as LocalStoreError {
                guard case .sqlite(let message) = error, message.contains("duplicate column name") else {
                    throw error
                }
            }
        }
        // ALTER cannot relax the old `text TEXT NOT NULL`: locking a row
        // needs text NULL. A table created before locking keeps that
        // constraint, so it is rebuilt once with the data copied over.
        if try !rows(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'notes' AND sql LIKE '%locked%'",
            read: { columnInt($0, 0) }
        ).isEmpty {
            try exec(
                """
                BEGIN IMMEDIATE;
                CREATE TABLE notes_new (
                  id           TEXT PRIMARY KEY,
                  text         TEXT,
                  deleted      INTEGER NOT NULL,
                  base_version INTEGER NOT NULL,
                  local_rev    INTEGER NOT NULL,
                  synced_rev   INTEGER NOT NULL,
                  updated_at   INTEGER NOT NULL,
                  locked       INTEGER NOT NULL DEFAULT 0,
                  blob         BLOB
                );
                INSERT INTO notes_new (id, text, deleted, base_version, local_rev, synced_rev, updated_at)
                  SELECT id, text, deleted, base_version, local_rev, synced_rev, updated_at FROM notes;
                DROP TABLE notes;
                ALTER TABLE notes_new RENAME TO notes;
                COMMIT;
                """)
        }
    }

    // MARK: editor-facing API

    /// Every not-deleted note, locked rows included; what a locked row shows
    /// in the list is the app's decision.
    public func notes() throws -> [Note] {
        try rows(
            "SELECT \(Self.noteColumns) FROM notes WHERE deleted = 0 ORDER BY updated_at DESC",
            read: Self.readNote
        )
    }

    public func note(id: String) throws -> Note? {
        try rows(
            "SELECT \(Self.noteColumns) FROM notes WHERE id = ?",
            bind: { bindText($0, 1, id) },
            read: Self.readNote
        ).first
    }

    public func createNote(id: String, text: String, now: Int) throws {
        try update(
            "INSERT INTO notes (id, text, deleted, base_version, local_rev, synced_rev, updated_at) VALUES (?, ?, 0, 0, 1, 0, ?)",
            bind: {
                bindText($0, 1, id)
                bindText($0, 2, text)
                bindInt($0, 3, now)
            }
        )
    }

    /// Writes the editor's text. On a locked note this is the unlock: the
    /// plaintext replaces the blob, so the locked/text pairing never breaks.
    public func setText(id: String, text: String, now: Int) throws {
        let changed = try update(
            "UPDATE notes SET text = ?, blob = NULL, locked = 0, updated_at = ?, local_rev = local_rev + 1 WHERE id = ?",
            bind: {
                bindText($0, 1, text)
                bindInt($0, 2, now)
                bindText($0, 3, id)
            }
        )
        guard changed == 1 else {
            throw LocalStoreError.unexpectedState("setText on missing note \(id)")
        }
    }

    /// Locks an unlocked note: the plaintext leaves the store and only the
    /// caller's locked blob stays. `base_version` does not move — the server
    /// has never seen the locked blob, so the note stays dirty and the push
    /// uploads it verbatim.
    public func lockNote(id: String, blob: Data, now: Int) throws {
        precondition(
            NotesCrypto.blobIsLockedNote(blob),
            "lockNote on \(id) with a blob without the 0x02 format byte"
        )
        let changed = try update(
            "UPDATE notes SET text = NULL, blob = ?, locked = 1, updated_at = ?, local_rev = local_rev + 1 WHERE id = ? AND locked = 0",
            bind: {
                bindBlob($0, 1, blob)
                bindInt($0, 2, now)
                bindText($0, 3, id)
            }
        )
        guard changed == 1 else {
            throw LocalStoreError.unexpectedState("lockNote on missing or already locked note \(id)")
        }
    }

    /// Stores a new blob for an already locked note: an edit made while the
    /// note is open in a session (the caller reseals), or a rewrap. Verbatim,
    /// no master-key encryption.
    public func setLockedBlob(id: String, blob: Data, now: Int) throws {
        precondition(
            NotesCrypto.blobIsLockedNote(blob),
            "setLockedBlob on \(id) with a blob without the 0x02 format byte"
        )
        try transaction {
            let locked = try self.rows(
                "SELECT locked FROM notes WHERE id = ?",
                bind: { bindText($0, 1, id) },
                read: { columnInt($0, 0) == 1 }
            ).first
            guard locked == true else {
                throw LocalStoreError.unexpectedState("setLockedBlob on missing or unlocked note \(id)")
            }
            try self.update(
                "UPDATE notes SET blob = ?, updated_at = ?, local_rev = local_rev + 1 WHERE id = ?",
                bind: {
                    bindBlob($0, 1, blob)
                    bindInt($0, 2, now)
                    bindText($0, 3, id)
                }
            )
        }
    }

    public func deleteNote(id: String, now: Int) throws {
        try transaction {
            guard let note = try self.note(id: id) else {
                throw LocalStoreError.unexpectedState("deleteNote on missing note \(id)")
            }
            if note.baseVersion == 0 {
                try self.update("DELETE FROM notes WHERE id = ?", bind: { bindText($0, 1, id) })
            } else {
                try self.update(
                    "UPDATE notes SET deleted = 1, local_rev = local_rev + 1, updated_at = ? WHERE id = ?",
                    bind: {
                        bindInt($0, 1, now)
                        bindText($0, 2, id)
                    }
                )
            }
        }
    }

    // MARK: sync-internal API (Sync shares this target; every write on an
    // existing row is guarded by the local_rev read before the network call,
    // PLAN.md sync guard)

    func dirtyNotes() throws -> [Note] {
        try rows(
            "SELECT \(Self.noteColumns) FROM notes WHERE local_rev > synced_rev ORDER BY updated_at",
            read: Self.readNote
        )
    }

    /// Clean, uploaded notes — the ones a full resync must have seen returned.
    func cleanSyncedNotes() throws -> [Note] {
        try rows(
            "SELECT \(Self.noteColumns) FROM notes WHERE deleted = 0 AND base_version > 0 AND local_rev = synced_rev",
            read: Self.readNote
        )
    }

    /// Push 200: accepted at `version`. A delete whose note was not edited
    /// during the upload removes the row.
    func pushAccepted(id: String, rememberedRev: Int, version: Int) throws {
        try transaction {
            let changed = try self.update(
                "UPDATE notes SET base_version = ?, synced_rev = ? WHERE id = ? AND local_rev = ?",
                bind: {
                    bindInt($0, 1, version)
                    bindInt($0, 2, rememberedRev)
                    bindText($0, 3, id)
                    bindInt($0, 4, rememberedRev)
                }
            )
            guard changed == 1 else { return }
            let deleted = try self.rows(
                "SELECT deleted FROM notes WHERE id = ? AND local_rev = ?",
                bind: {
                    bindText($0, 1, id)
                    bindInt($0, 2, rememberedRev)
                },
                read: { columnInt($0, 0) }
            ).first
            if deleted == 1 {
                try self.update("DELETE FROM notes WHERE id = ?", bind: { bindText($0, 1, id) })
            }
        }
    }

    /// Push 409, current null or a restored older server: rebase, stay dirty.
    func pushStaleBase(id: String, rememberedRev: Int, baseVersion: Int) throws {
        try update(
            "UPDATE notes SET base_version = ? WHERE id = ? AND local_rev = ?",
            bind: {
                bindInt($0, 1, baseVersion)
                bindText($0, 2, id)
                bindInt($0, 3, rememberedRev)
            }
        )
    }

    /// Pull on a clean local note older than the row (restored server): keep
    /// the local text, mark dirty so the next push re-uploads it.
    func pullMarkLocalNewer(id: String, rememberedRev: Int, version: Int) throws {
        try update(
            "UPDATE notes SET base_version = ?, synced_rev = local_rev - 1 WHERE id = ? AND local_rev = ?",
            bind: {
                bindInt($0, 1, version)
                bindText($0, 2, id)
                bindInt($0, 3, rememberedRev)
            }
        )
    }

    /// Pull of a deleted row, or a conflict where both sides deleted: remove
    /// the local row unless the user edited it after the read.
    func pullRemove(id: String, rememberedRev: Int) throws {
        try update(
            "DELETE FROM notes WHERE id = ? AND local_rev = ?",
            bind: {
                bindText($0, 1, id)
                bindInt($0, 2, rememberedRev)
            }
        )
    }

    /// Pull of a format-0x01 row onto a clean local row; also reaches a
    /// locally deleted row the server has since brought back, undeleting it,
    /// and unlocks a locally locked clean note the server has since unlocked.
    func pullOverwrite(id: String, rememberedRev: Int, text: String, version: Int, updatedAt: Int) throws {
        try update(
            "UPDATE notes SET text = ?, blob = NULL, locked = 0, deleted = 0, base_version = ?, updated_at = ? WHERE id = ? AND local_rev = ?",
            bind: {
                bindText($0, 1, text)
                bindInt($0, 2, version)
                bindInt($0, 3, updatedAt)
                bindText($0, 4, id)
                bindInt($0, 5, rememberedRev)
            }
        )
    }

    func pullInsert(id: String, text: String, version: Int, updatedAt: Int) throws {
        try update(
            "INSERT INTO notes (id, text, deleted, base_version, local_rev, synced_rev, updated_at) VALUES (?, ?, 0, ?, 1, 1, ?)",
            bind: {
                bindText($0, 1, id)
                bindText($0, 2, text)
                bindInt($0, 3, version)
                bindInt($0, 4, updatedAt)
            }
        )
    }

    /// Pull of a locked row (blob byte 0x02): the blob is stored verbatim —
    /// the master key never touches it, no plaintext exists.
    func pullInsertLocked(id: String, blob: Data, version: Int, updatedAt: Int) throws {
        try update(
            "INSERT INTO notes (id, text, blob, locked, deleted, base_version, local_rev, synced_rev, updated_at) VALUES (?, NULL, ?, 1, 0, ?, 1, 1, ?)",
            bind: {
                bindText($0, 1, id)
                bindBlob($0, 2, blob)
                bindInt($0, 3, version)
                bindInt($0, 4, updatedAt)
            }
        )
    }

    /// Same, onto an existing clean local row.
    func pullOverwriteLocked(id: String, rememberedRev: Int, blob: Data, version: Int, updatedAt: Int) throws {
        try update(
            "UPDATE notes SET text = NULL, blob = ?, locked = 1, deleted = 0, base_version = ?, updated_at = ? WHERE id = ? AND local_rev = ?",
            bind: {
                bindBlob($0, 1, blob)
                bindInt($0, 2, version)
                bindInt($0, 3, updatedAt)
                bindText($0, 4, id)
                bindInt($0, 5, rememberedRev)
            }
        )
    }

    /// Conflict, local deleted and the server edited: the server text wins,
    /// not deleted, clean. Replaces a locked tombstone too: blob and locked
    /// flag go with the text.
    func pullTakeServerText(id: String, rememberedRev: Int, text: String, version: Int, updatedAt: Int) throws {
        try update(
            "UPDATE notes SET text = ?, blob = NULL, locked = 0, deleted = 0, base_version = ?, synced_rev = local_rev, updated_at = ? WHERE id = ? AND local_rev = ?",
            bind: {
                bindText($0, 1, text)
                bindInt($0, 2, version)
                bindInt($0, 3, updatedAt)
                bindText($0, 4, id)
                bindInt($0, 5, rememberedRev)
            }
        )
    }

    /// Lost in a server restore: base 0 and dirty, so the next push
    /// re-creates it.
    func recreateAfterRestore(id: String, rememberedRev: Int) throws {
        try update(
            "UPDATE notes SET base_version = 0, synced_rev = local_rev - 1 WHERE id = ? AND local_rev = ?",
            bind: {
                bindText($0, 1, id)
                bindInt($0, 2, rememberedRev)
            }
        )
    }

    /// A conflict copy holding the server text; the server accepts it as a
    /// create, so the table never loops.
    func insertConflictCopy(id: String, text: String, updatedAt: Int) throws {
        try update(
            "INSERT INTO notes (id, text, deleted, base_version, local_rev, synced_rev, updated_at) VALUES (?, ?, 0, 0, 1, 0, ?)",
            bind: {
                bindText($0, 1, id)
                bindText($0, 2, text)
                bindInt($0, 3, updatedAt)
            }
        )
    }

    func syncValue(forKey key: String) throws -> String? {
        try rows(
            "SELECT value FROM sync_state WHERE key = ?",
            bind: { bindText($0, 1, key) },
            read: { columnText($0, 0) }
        ).first
    }

    func setSyncValue(forKey key: String, value: String) throws {
        try update(
            "INSERT INTO sync_state (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            bind: {
                bindText($0, 1, key)
                bindText($0, 2, value)
            }
        )
    }

    /// One local transaction per pulled page (PLAN.md, Pull).
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try exec("COMMIT")
            return result
        } catch {
            // The original error is the reportable one; if the rollback also
            // fails, SQLite's own recovery handles the open transaction.
            try? exec("ROLLBACK")
            throw error
        }
    }

    // MARK: plumbing

    private static func readNote(_ stmt: OpaquePointer) -> Note {
        Note(
            id: columnText(stmt, 0),
            text: columnTextOrNil(stmt, 1),
            deleted: columnInt(stmt, 2) == 1,
            baseVersion: columnInt(stmt, 3),
            localRev: columnInt(stmt, 4),
            syncedRev: columnInt(stmt, 5),
            updatedAt: columnInt(stmt, 6),
            isLocked: columnInt(stmt, 7) == 1,
            blob: columnBlobOrNil(stmt, 8)
        )
    }

    private func exec(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db.handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(error)
            throw LocalStoreError.sqlite("\(message): \(sql)")
        }
    }

    private func prepare(_ sql: String, _ bind: (OpaquePointer) throws -> Void) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db.handle, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            throw LocalStoreError.sqlite("\(String(cString: sqlite3_errmsg(db.handle))): \(sql)")
        }
        do {
            try bind(prepared)
        } catch {
            sqlite3_finalize(prepared)
            throw error
        }
        return prepared
    }

    private func rows<T>(_ sql: String, bind: (OpaquePointer) throws -> Void = { _ in }, read: (OpaquePointer) throws -> T) throws
        -> [T]
    {
        let stmt = try prepare(sql, bind)
        defer { sqlite3_finalize(stmt) }
        var result: [T] = []
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            result.append(try read(stmt))
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else {
            throw LocalStoreError.sqlite("\(String(cString: sqlite3_errmsg(db.handle))): \(sql)")
        }
        return result
    }

    @discardableResult
    private func update(_ sql: String, bind: (OpaquePointer) throws -> Void = { _ in }) throws -> Int {
        let stmt = try prepare(sql, bind)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LocalStoreError.sqlite("\(String(cString: sqlite3_errmsg(db.handle))): \(sql)")
        }
        return Int(sqlite3_changes(db.handle))
    }
}
