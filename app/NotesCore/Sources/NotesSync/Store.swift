import Foundation
import NotesCrypto
import SQLite3

/// Internal: the app surfaces failures as strings, so no caller outside the
/// target needs to match on the case; tests reach it via @testable.
enum LocalStoreError: Error {
    case sqlite(String)
    /// An editor-facing call named a row that does not exist, or whose
    /// locked state the call excludes.
    case unexpectedState(String)
}

// -1 is SQLITE_TRANSIENT: SQLite copies the bound bytes before returning.
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func bindText(in stmt: OpaquePointer, at index: Int32, value: String?) {
    guard let value else {
        sqlite3_bind_null(stmt, index)
        return
    }
    sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
}

private func bindInt(in stmt: OpaquePointer, at index: Int32, value: Int) {
    sqlite3_bind_int64(stmt, index, Int64(value))
}

private func bindBlob(in stmt: OpaquePointer, at index: Int32, value: Data?) {
    guard let value else {
        sqlite3_bind_null(stmt, index)
        return
    }
    _ = value.withUnsafeBytes { buffer in
        sqlite3_bind_blob(stmt, index, buffer.baseAddress, Int32(value.count), sqliteTransient)
    }
}

private func columnText(from stmt: OpaquePointer, at index: Int32) -> String {
    String(cString: sqlite3_column_text(stmt, index))
}

private func columnTextOrNil(from stmt: OpaquePointer, at index: Int32) -> String? {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
    return columnText(from: stmt, at: index)
}

private func columnBlobOrNil(from stmt: OpaquePointer, at index: Int32) -> Data? {
    guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
    // SQL NULL returned above; the SQLite driver scans a zero-length blob
    // as a nil pointer too, so nil here still means Data().
    guard let bytes = sqlite3_column_blob(stmt, index) else { return Data() }
    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, index)))
}

private func columnInt(from stmt: OpaquePointer, at index: Int32) -> Int {
    Int(sqlite3_column_int64(stmt, index))
}

/// What a pulled row carries: plaintext decrypted from an ordinary (0x01)
/// blob, or a locked blob (0x02) stored verbatim — exactly one, never both.
enum PulledContent: Sendable, Equatable {
    case text(String)
    case lockedBlob(Data)

    var text: String? {
        if case .text(let plain) = self { return plain }
        return nil
    }

    var blob: Data? {
        if case .lockedBlob(let stored) = self { return stored }
        return nil
    }
}

/// One write the pull makes on the page's rows, conditional on the revision
/// the engine read: an editor write that landed in between wins, the write
/// is dropped, and the note's own push resolves the divergence.
enum PageAction {
    case insert(id: String, content: PulledContent, version: Int, editedAt: Int)
    case replace(id: String, expectedRevision: Int, content: PulledContent, version: Int, editedAt: Int)
    case keepLocal(id: String, expectedRevision: Int, version: Int)
    case remove(id: String, expectedRevision: Int)
}

/// The full-resync bookkeeping a page's transaction carries.
enum ResyncStep {
    /// An ordinary page.
    case none
    /// The first page of a full resync: set the flag, drop the seen ids,
    /// record this page's.
    case start(ids: [String])
    /// A later resync page: record this page's ids.
    case page(ids: [String])
    /// The last resync page: record this page's ids, mark every clean
    /// uploaded note the walk never returned dirty on no base, then clear
    /// the flag and the ids — all in this page's one transaction, so a
    /// crash simply restarts the walk.
    case finish(ids: [String])
}

/// One SQLite connection. @unchecked because OpaquePointer is not Sendable;
/// the handle is opened with SQLITE_OPEN_FULLMUTEX, which serializes access
/// to it, so sharing it across threads is safe.
private struct Connection: @unchecked Sendable {
    let handle: OpaquePointer
}

/// Every note lives here, in one SQLite file; the store owns the schema, the
/// migration, and every transaction.
///
/// One lock is held across each method, so every call is atomic to every
/// other caller: an editor write can never join a sync's open transaction,
/// and the lock never spans a network call because the sync-facing methods
/// are short and synchronous — the engine reads before it sends and writes
/// after, the compare-and-set on `revision` closing each read-to-write gap.
public final class LocalStore: Sendable {
    private static let noteColumns = "id, text, blob, edited_at, base_version, deleted, dirty, revision"

    private static let schema = """
        CREATE TABLE notes (
          id           TEXT PRIMARY KEY,   -- lowercase UUID, chosen by the caller
          text         TEXT,               -- plaintext; NULL exactly while locked and on tombstones
          blob         BLOB,               -- locked-note blob; non-NULL exactly while locked
          edited_at    INTEGER NOT NULL,   -- unix ms, caller-given at each write, server-given on pull
          base_version INTEGER NOT NULL,   -- server version this content was based on; 0 = never uploaded
          deleted      INTEGER NOT NULL,   -- 1 = tombstone awaiting its delete upload
          dirty        INTEGER NOT NULL,   -- 1 = no accepted upload has caught up with the last edit
          revision     INTEGER NOT NULL,   -- guard token, bumped by every editor write
          CHECK (
            (deleted = 1 AND text IS NULL AND blob IS NULL)
            OR (deleted = 0 AND (text IS NULL) != (blob IS NULL))
          )
        )
        """

    private let db: Connection
    private let lock = NSLock()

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
        switch try scalarInt("PRAGMA user_version") {
        case 1:
            break  // the current file format
        case 0:
            // No version stamp means a file an older build wrote — or a
            // fresh one. Both take the one rebuild path; it creates the
            // schema when there is no notes table and carries every column
            // it finds when there is.
            if try tableExists("notes") {
                try rebuild()
            } else {
                try createSchema()
            }
        case let version:
            throw LocalStoreError.sqlite("store file version \(version) is newer than this build reads")
        }
    }

    /// Creates the schema and stamps the file format.
    ///
    /// Fresh file only.
    private func createSchema() throws {
        try exec(
            """
            BEGIN IMMEDIATE;
            \(Self.schema);
            CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE resync_seen (id TEXT PRIMARY KEY);
            CREATE INDEX notes_list ON notes(deleted, edited_at DESC);
            CREATE INDEX notes_push ON notes(dirty, edited_at);
            PRAGMA user_version = 1;
            COMMIT;
            """)
    }

    /// Carries a pre-versioning file into the current shape: one transaction
    /// that rebuilds the notes table from the columns the file actually has,
    /// so every shape an older build wrote comes across — a pre-locking
    /// file, a file an interrupted open left ALTERed, and every
    /// current-build file with its locked notes' blobs.
    ///
    /// Tombstone content is dropped (the tombstone carries no content);
    /// nothing else is lost, and nothing clean becomes dirty.
    private func rebuild() throws {
        // The old builds' shapes all have these columns; the blob column
        // exists only where a build that knew locking had opened the file.
        let columns = try tableColumns("notes")
        let blobExpression = columns.contains("blob") ? "blob" : "NULL"
        let newTable = Self.schema.replacingOccurrences(of: "CREATE TABLE notes (", with: "CREATE TABLE notes_new (")
        try exec(
            """
            BEGIN IMMEDIATE;
            \(newTable);
            CREATE TABLE IF NOT EXISTS sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS resync_seen (id TEXT PRIMARY KEY);
            UPDATE sync_state SET key = 'resume' WHERE key = 'cursor';
            INSERT INTO notes_new (id, text, blob, edited_at, base_version, deleted, dirty, revision)
              SELECT id,
                     CASE WHEN deleted = 1 THEN NULL ELSE text END,
                     CASE WHEN deleted = 1 THEN NULL ELSE \(blobExpression) END,
                     updated_at,
                     base_version,
                     deleted,
                     local_rev > synced_rev,
                     rowid
              FROM notes;
            DROP TABLE notes;
            ALTER TABLE notes_new RENAME TO notes;
            CREATE INDEX notes_list ON notes(deleted, edited_at DESC);
            CREATE INDEX notes_push ON notes(dirty, edited_at);
            PRAGMA user_version = 1;
            COMMIT;
            """)
    }

    // MARK: editor-facing API

    /// Every not-deleted note, locked rows included; what a locked row shows
    /// in the list is the app's decision.
    public func notes() throws -> [Note] {
        try locked {
            try rows(
                "SELECT \(Self.noteColumns) FROM notes WHERE deleted = 0 ORDER BY edited_at DESC",
                read: Self.readNote
            )
        }
    }

    public func note(id: String) throws -> Note? {
        try locked { try readNote(id: id) }
    }

    /// The editor's create and the sync conflict copy (the server accepts it
    /// as a create, so the table never loops) both go through this shape.
    public func createNote(id: String, text: String, now: Int) throws {
        try locked {
            try update(
                "INSERT INTO notes (id, text, edited_at, base_version, deleted, dirty, revision) VALUES (?, ?, ?, 0, 0, 1, 1)",
                bind: {
                    bindText(in: $0, at: 1, value: id)
                    bindText(in: $0, at: 2, value: text)
                    bindInt(in: $0, at: 3, value: now)
                }
            )
        }
    }

    /// On a locked note this is the unlock: the plaintext replaces the blob,
    /// so the locked/text pairing never breaks.
    public func setText(id: String, text: String, now: Int) throws {
        try locked {
            let changed = try update(
                "UPDATE notes SET text = ?, blob = NULL, dirty = 1, revision = revision + 1, edited_at = ? WHERE id = ?",
                bind: {
                    bindText(in: $0, at: 1, value: text)
                    bindInt(in: $0, at: 2, value: now)
                    bindText(in: $0, at: 3, value: id)
                }
            )
            guard changed == 1 else {
                throw LocalStoreError.unexpectedState("setText on missing note \(id)")
            }
        }
    }

    /// Locks an unlocked note: the plaintext leaves the store and only the
    /// caller's locked blob stays. `base_version` does not move — the server
    /// has never seen the locked blob, so the note stays dirty and the push
    /// uploads it verbatim.
    public func lockNote(id: String, blob: Data, now: Int) throws {
        precondition(
            NotesCrypto.isLockedNote(blob),
            "lockNote on \(id) with a blob without the 0x02 format byte"
        )
        try locked {
            let changed = try update(
                "UPDATE notes SET text = NULL, blob = ?, dirty = 1, revision = revision + 1, edited_at = ? WHERE id = ? AND blob IS NULL",
                bind: {
                    bindBlob(in: $0, at: 1, value: blob)
                    bindInt(in: $0, at: 2, value: now)
                    bindText(in: $0, at: 3, value: id)
                }
            )
            guard changed == 1 else {
                throw LocalStoreError.unexpectedState("lockNote on missing or already locked note \(id)")
            }
        }
    }

    /// Stores a new blob for an already locked note: an edit made while the
    /// note is open in a session (the caller reseals), or a rewrap.
    ///
    /// Verbatim, no master-key encryption.
    public func setLockedBlob(id: String, blob: Data, now: Int) throws {
        precondition(
            NotesCrypto.isLockedNote(blob),
            "setLockedBlob on \(id) with a blob without the 0x02 format byte"
        )
        try locked {
            let changed = try update(
                "UPDATE notes SET blob = ?, dirty = 1, revision = revision + 1, edited_at = ? WHERE id = ? AND blob IS NOT NULL AND deleted = 0",
                bind: {
                    bindBlob(in: $0, at: 1, value: blob)
                    bindInt(in: $0, at: 2, value: now)
                    bindText(in: $0, at: 3, value: id)
                }
            )
            guard changed == 1 else {
                throw LocalStoreError.unexpectedState("setLockedBlob on missing or unlocked note \(id)")
            }
        }
    }

    public func deleteNote(id: String, now: Int) throws {
        try locked {
            guard let note = try readNote(id: id) else {
                throw LocalStoreError.unexpectedState("deleteNote on missing note \(id)")
            }
            if note.baseVersion == 0 {
                // Never uploaded: the next sync sends nothing for it.
                try update("DELETE FROM notes WHERE id = ?", bind: { bindText(in: $0, at: 1, value: id) })
            } else {
                // The tombstone carries no content — a delete on the wire
                // has no blob.
                try update(
                    """
                    UPDATE notes SET deleted = 1, text = NULL, blob = NULL, dirty = 1,
                      revision = revision + 1, edited_at = ? WHERE id = ?
                    """,
                    bind: {
                        bindInt(in: $0, at: 1, value: now)
                        bindText(in: $0, at: 2, value: id)
                    }
                )
            }
        }
    }

    /// The editor's undo of deleteNote: writes the captured note back exactly
    /// as captured, dirty, with its revision raised past any delete upload
    /// already in flight — so an accepted delete can never land after the
    /// restore and erase the undo.
    ///
    /// A row the tombstone push already removed is recreated; the next push
    /// uploads the restore (an undelete for a base above 0, a create for 0).
    public func restoreNote(_ note: Note) throws {
        try locked {
            if try readNote(id: note.id) != nil {
                try update(
                    """
                    UPDATE notes SET text = ?, blob = ?, deleted = 0, dirty = 1, base_version = ?,
                      revision = revision + 1, edited_at = ? WHERE id = ?
                    """,
                    bind: {
                        bindText(in: $0, at: 1, value: note.text)
                        bindBlob(in: $0, at: 2, value: note.blob)
                        bindInt(in: $0, at: 3, value: note.baseVersion)
                        bindInt(in: $0, at: 4, value: note.updatedAt)
                        bindText(in: $0, at: 5, value: note.id)
                    }
                )
            } else {
                try update(
                    "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES (?, ?, ?, ?, ?, 0, 1, 1)",
                    bind: {
                        bindText(in: $0, at: 1, value: note.id)
                        bindText(in: $0, at: 2, value: note.text)
                        bindBlob(in: $0, at: 3, value: note.blob)
                        bindInt(in: $0, at: 4, value: note.updatedAt)
                        bindInt(in: $0, at: 5, value: note.baseVersion)
                    }
                )
            }
        }
    }

    // MARK: sync-facing API (Sync shares this target; every guarded write
    // below checks the revision the engine read before the network call)

    /// Everything dirty, oldest edit first: the push snapshot.
    func dirtyNotes() throws -> [Note] {
        try locked {
            try rows(
                "SELECT \(Self.noteColumns) FROM notes WHERE dirty = 1 ORDER BY edited_at",
                read: Self.readNote
            )
        }
    }

    /// The pull's resume point; nil before the first pull.
    var pullCursor: Int? {
        get throws { try locked { try stateInt(forKey: "resume") } }
    }

    /// The server epoch the resume point belongs to; nil before the first pull.
    var pullEpoch: String? {
        get throws { try locked { try stateValue(forKey: "epoch") } }
    }

    /// Whether a full-resync walk is unfinished — set with its first page,
    /// cleared with its last, so a crash mid-walk resumes the same walk and
    /// its sweep instead of silently dropping it.
    var resyncPending: Bool {
        get throws { try locked { try stateValue(forKey: "resync") == "1" } }
    }

    /// Applies one push plan under the row's compare-and-set.
    ///
    /// `false` means an editor edit won between the read and the write: the
    /// plan is
    /// dropped and the sync skips the note — the next sync resolves it. The
    /// whole plan is one transaction, so a crash cannot leave a conflict
    /// copy without its rebase or duplicate it on the retry.
    func applyPush(_ plan: PushPlan, note: Note) throws -> Bool {
        try locked {
            try transaction {
                switch plan {
                case .ack(let version):
                    let changed = try self.update(
                        "UPDATE notes SET base_version = ?, dirty = 0 WHERE id = ? AND revision = ?",
                        bind: {
                            bindInt(in: $0, at: 1, value: version)
                            bindText(in: $0, at: 2, value: note.id)
                            bindInt(in: $0, at: 3, value: note.revision)
                        }
                    )
                    guard changed == 1 else { return false }
                    if note.deleted {
                        // The delete landed; the row's job is done.
                        try self.update(
                            "DELETE FROM notes WHERE id = ? AND deleted = 1",
                            bind: { bindText(in: $0, at: 1, value: note.id) })
                    }
                    return true
                case .rebase(let baseVersion):
                    return try self.update(
                        "UPDATE notes SET base_version = ? WHERE id = ? AND revision = ?",
                        bind: {
                            bindInt(in: $0, at: 1, value: baseVersion)
                            bindText(in: $0, at: 2, value: note.id)
                            bindInt(in: $0, at: 3, value: note.revision)
                        }
                    ) == 1
                case .takeServer(let text, let version, let editedAt):
                    return try self.update(
                        """
                        UPDATE notes SET text = ?, blob = NULL, deleted = 0, dirty = 0,
                          base_version = ?, edited_at = ? WHERE id = ? AND revision = ?
                        """,
                        bind: {
                            bindText(in: $0, at: 1, value: text)
                            bindInt(in: $0, at: 2, value: version)
                            bindInt(in: $0, at: 3, value: editedAt)
                            bindText(in: $0, at: 4, value: note.id)
                            bindInt(in: $0, at: 5, value: note.revision)
                        }
                    ) == 1
                case .remove:
                    return try self.update(
                        "DELETE FROM notes WHERE id = ? AND revision = ?",
                        bind: {
                            bindText(in: $0, at: 1, value: note.id)
                            bindInt(in: $0, at: 2, value: note.revision)
                        }
                    ) == 1
                case .rebaseWithCopy(let baseVersion, let copy):
                    let changed = try self.update(
                        "UPDATE notes SET base_version = ? WHERE id = ? AND revision = ?",
                        bind: {
                            bindInt(in: $0, at: 1, value: baseVersion)
                            bindText(in: $0, at: 2, value: note.id)
                            bindInt(in: $0, at: 3, value: note.revision)
                        }
                    )
                    guard changed == 1 else { return false }
                    try self.update(
                        "INSERT INTO notes (id, text, edited_at, base_version, deleted, dirty, revision) VALUES (?, ?, ?, 0, 0, 1, 1)",
                        bind: {
                            bindText(in: $0, at: 1, value: copy.id)
                            bindText(in: $0, at: 2, value: copy.text)
                            bindInt(in: $0, at: 3, value: copy.editedAt)
                        }
                    )
                    return true
                }
            }
        }
    }

    /// Applies one pulled page: the rows' guarded writes, then the resume
    /// point and epoch, then the resync bookkeeping — one transaction, the
    /// crash boundary.
    ///
    /// Each write is conditional on the revision the engine read; a lost
    /// write is simply skipped.
    func applyPage(resume: Int, epoch: String, actions: [PageAction], resync: ResyncStep) throws {
        try locked {
            try transaction {
                for action in actions {
                    switch action {
                    case .insert(let id, let content, let version, let editedAt):
                        try self.update(
                            "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES (?, ?, ?, ?, ?, 0, 0, 1)",
                            bind: {
                                bindText(in: $0, at: 1, value: id)
                                bindText(in: $0, at: 2, value: content.text)
                                bindBlob(in: $0, at: 3, value: content.blob)
                                bindInt(in: $0, at: 4, value: editedAt)
                                bindInt(in: $0, at: 5, value: version)
                            }
                        )
                    case .replace(let id, let expectedRevision, let content, let version, let editedAt):
                        try self.update(
                            """
                            UPDATE notes SET text = ?, blob = ?, deleted = 0, dirty = 0,
                              base_version = ?, edited_at = ? WHERE id = ? AND revision = ?
                            """,
                            bind: {
                                bindText(in: $0, at: 1, value: content.text)
                                bindBlob(in: $0, at: 2, value: content.blob)
                                bindInt(in: $0, at: 3, value: version)
                                bindInt(in: $0, at: 4, value: editedAt)
                                bindText(in: $0, at: 5, value: id)
                                bindInt(in: $0, at: 6, value: expectedRevision)
                            }
                        )
                    case .keepLocal(let id, let expectedRevision, let version):
                        try self.update(
                            "UPDATE notes SET dirty = 1, base_version = ? WHERE id = ? AND revision = ?",
                            bind: {
                                bindInt(in: $0, at: 1, value: version)
                                bindText(in: $0, at: 2, value: id)
                                bindInt(in: $0, at: 3, value: expectedRevision)
                            }
                        )
                    case .remove(let id, let expectedRevision):
                        try self.update(
                            "DELETE FROM notes WHERE id = ? AND revision = ?",
                            bind: {
                                bindText(in: $0, at: 1, value: id)
                                bindInt(in: $0, at: 2, value: expectedRevision)
                            }
                        )
                    }
                }
                switch resync {
                case .none:
                    break
                case .start(let ids):
                    try self.update("DELETE FROM resync_seen")
                    try self.setSyncValue(forKey: "resync", value: "1")
                    try self.recordSeen(ids)
                case .page(let ids):
                    try self.recordSeen(ids)
                case .finish(let ids):
                    try self.recordSeen(ids)
                    // Clean uploaded notes the walk never returned were
                    // lost in the restore: re-create them on the next push.
                    try self.update(
                        """
                        UPDATE notes SET dirty = 1, base_version = 0
                        WHERE deleted = 0 AND base_version > 0 AND dirty = 0
                          AND id NOT IN (SELECT id FROM resync_seen)
                        """)
                    try self.update("DELETE FROM resync_seen")
                    try self.update("DELETE FROM sync_state WHERE key = 'resync'")
                }
                try self.setSyncValue(forKey: "resume", value: String(resume))
                try self.setSyncValue(forKey: "epoch", value: epoch)
            }
        }
    }

    // MARK: plumbing

    /// Every method body runs under this lock; no public method may call
    /// another (the lock is not re-entrant) — they share the unlocked
    /// helpers instead.
    @discardableResult
    private func locked<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func readNote(id: String) throws -> Note? {
        try rows(
            "SELECT \(Self.noteColumns) FROM notes WHERE id = ?",
            read: Self.readNote,
            bind: { bindText(in: $0, at: 1, value: id) }
        ).first
    }

    private static func readNote(from stmt: OpaquePointer) -> Note {
        Note(
            id: columnText(from: stmt, at: 0),
            text: columnTextOrNil(from: stmt, at: 1),
            updatedAt: columnInt(from: stmt, at: 3),
            blob: columnBlobOrNil(from: stmt, at: 2),
            deleted: columnInt(from: stmt, at: 5) == 1,
            baseVersion: columnInt(from: stmt, at: 4),
            dirty: columnInt(from: stmt, at: 6) == 1,
            revision: columnInt(from: stmt, at: 7)
        )
    }

    private func recordSeen(_ ids: [String]) throws {
        for id in ids {
            try update("INSERT OR REPLACE INTO resync_seen (id) VALUES (?)", bind: { bindText(in: $0, at: 1, value: id) })
        }
    }

    private func stateValue(forKey key: String) throws -> String? {
        try rows(
            "SELECT value FROM sync_state WHERE key = ?",
            read: { columnText(from: $0, at: 0) },
            bind: { bindText(in: $0, at: 1, value: key) }
        ).first
    }

    private func stateInt(forKey key: String) throws -> Int? {
        try stateValue(forKey: key).flatMap(Int.init)
    }

    private func setSyncValue(forKey key: String, value: String) throws {
        try update(
            "INSERT INTO sync_state (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            bind: {
                bindText(in: $0, at: 1, value: key)
                bindText(in: $0, at: 2, value: value)
            }
        )
    }

    private func tableExists(_ name: String) throws -> Bool {
        try !rows(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
            read: { columnInt(from: $0, at: 0) },
            bind: { bindText(in: $0, at: 1, value: name) }
        ).isEmpty
    }

    private func tableColumns(_ name: String) throws -> [String] {
        try rows(
            "PRAGMA table_info(\(name))",
            read: { columnText(from: $0, at: 1) }
        )
    }

    private func scalarInt(_ sql: String) throws -> Int {
        try rows(sql, read: { columnInt(from: $0, at: 0) }).first ?? 0
    }

    /// One local transaction per plan and per pulled page; the caller holds
    /// the store lock, so nothing writes between its BEGIN and COMMIT.
    private func transaction<T>(_ body: () throws -> T) throws -> T {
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

    private func exec(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db.handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(error)
            throw LocalStoreError.sqlite("\(message): \(sql)")
        }
    }

    private func prepare(_ sql: String, bind: (OpaquePointer) throws -> Void) throws -> OpaquePointer {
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

    private func rows<T>(_ sql: String, read: (OpaquePointer) throws -> T, bind: (OpaquePointer) throws -> Void = { _ in })
        throws -> [T]
    {
        let stmt = try prepare(sql, bind: bind)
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
        let stmt = try prepare(sql, bind: bind)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LocalStoreError.sqlite("\(String(cString: sqlite3_errmsg(db.handle))): \(sql)")
        }
        return Int(sqlite3_changes(db.handle))
    }
}
