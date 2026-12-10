import Foundation
import NotesCrypto
import SQLite3

enum LocalStoreError: Error {
    case sqlite(String)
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

private func bindInt(in stmt: OpaquePointer, at index: Int32, value: Int?) {
    guard let value else {
        sqlite3_bind_null(stmt, index)
        return
    }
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
    // The driver scans a zero-length blob as a nil pointer too, so nil here still means Data().
    guard let bytes = sqlite3_column_blob(stmt, index) else { return Data() }
    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, index)))
}

private func columnInt(from stmt: OpaquePointer, at index: Int32) -> Int {
    Int(sqlite3_column_int64(stmt, index))
}

public struct BlobChange: Equatable, Sendable {
    let id: String
    let expected: Data
    let blob: Data

    public init(id: String, expected: Data, blob: Data) {
        self.id = id
        self.expected = expected
        self.blob = blob
    }
}

public final class LocalStore: Sendable {
    fileprivate static let noteColumns = "id, text, blob, edited_at, base_version, deleted, dirty, revision"

    fileprivate static let resumeKey = "resume"
    fileprivate static let epochKey = "epoch"
    fileprivate static let resyncKey = "resync"

    fileprivate static let schema = """
        CREATE TABLE notes (
          id           TEXT PRIMARY KEY,
          text         TEXT,
          blob         BLOB,
          edited_at    INTEGER NOT NULL,
          base_version INTEGER NOT NULL,
          deleted      INTEGER NOT NULL,
          dirty        INTEGER NOT NULL,
          revision     INTEGER NOT NULL,
          CHECK (
            (deleted = 1 AND text IS NULL AND blob IS NULL)
            OR (deleted = 0 AND (text IS NULL) != (blob IS NULL))
          )
        )
        """

    fileprivate static let fileVersion = 1

    private let database: LockedConnection

    public init(path: URL) throws {
        database = try LockedConnection(path: path)
        try database.withLock { db in
            try db.exec("PRAGMA journal_mode = WAL")
            try db.exec("PRAGMA busy_timeout = 5000")
            switch try db.scalarInt("PRAGMA user_version") {
            case LocalStore.fileVersion:
                break
            case 0:
                if try db.tableExists("notes") {
                    try db.rebuild()
                } else {
                    try db.createSchema()
                }
            case let version:
                throw LocalStoreError.sqlite("store file version \(version) is newer than this build reads")
            }
        }
    }

    deinit {
        database.close()
    }

    public func notes() throws -> [Note] {
        try database.withLock { db in
            try db.rows(
                "SELECT \(Self.noteColumns) FROM notes WHERE deleted = 0 ORDER BY edited_at DESC, id",
                read: Self.readNote
            )
        }
    }

    public func note(id: String) throws -> Note? {
        try database.withLock { db in try db.readNote(id: id) }
    }

    public func createNote(id: String, text: String, now: Int) throws {
        try database.withLock { db in
            try db.update(
                "INSERT INTO notes (id, text, edited_at, base_version, deleted, dirty, revision) VALUES (?, ?, ?, 0, 0, 1, 0)",
                bind: {
                    bindText(in: $0, at: 1, value: id)
                    bindText(in: $0, at: 2, value: text)
                    bindInt(in: $0, at: 3, value: now)
                }
            )
        }
    }

    @discardableResult
    public func setText(id: String, text: String, now: Int) throws -> Bool {
        try database.withLock { db in
            let changed = try db.update(
                """
                UPDATE notes SET text = ?, dirty = 1, revision = revision + 1, edited_at = ?
                  WHERE id = ? AND blob IS NULL AND deleted = 0
                """,
                bind: {
                    bindText(in: $0, at: 1, value: text)
                    bindInt(in: $0, at: 2, value: now)
                    bindText(in: $0, at: 3, value: id)
                }
            )
            if changed == 1 {
                return true
            }
            guard try db.readNote(id: id) != nil else {
                throw LocalStoreError.unexpectedState("setText on missing note \(id)")
            }
            return false
        }
    }

    /// Seals a live plain note's text into a locked blob; false when no live plain note has that id.
    ///
    /// The `seal` runs under the store's lock with its write transaction open: it must not touch the store.
    public func sealPlainNote(id: String, now: Int, seal: (String) throws -> Data) throws -> Bool {
        try database.withLock { db in
            try db.transaction {
                guard let note = try db.readNote(id: id), !note.isDeleted, let text = note.text else { return false }
                let blob = try seal(text)
                precondition(
                    NotesCrypto.isLockedNote(blob), "sealPlainNote on \(id) with a blob without the 0x02 format byte")
                try db.update(
                    "UPDATE notes SET text = NULL, blob = ?, dirty = 1, revision = revision + 1, edited_at = ? WHERE id = ?",
                    bind: {
                        bindBlob(in: $0, at: 1, value: blob)
                        bindInt(in: $0, at: 2, value: now)
                        bindText(in: $0, at: 3, value: id)
                    }
                )
                return true
            }
        }
    }

    public func replaceLockedBlobs(_ changes: [BlobChange], now: Int) throws -> [String] {
        try writeLockedBlobs(changes, editedAt: now)
    }

    /// Writes each change whose row still holds its expected blob and returns their ids. A re-wrap under another
    /// password edits nothing, so each row keeps its edit date and its place in the list.
    public func rewrapLockedBlobs(_ changes: [BlobChange]) throws -> [String] {
        try writeLockedBlobs(changes, editedAt: nil)
    }

    private func writeLockedBlobs(_ changes: [BlobChange], editedAt: Int?) throws -> [String] {
        for change in changes {
            precondition(
                NotesCrypto.isLockedNote(change.blob),
                "a locked-blob write on \(change.id) with a blob without the 0x02 format byte"
            )
        }
        return try database.withLock { db in
            try db.transaction {
                var written: [String] = []
                for change in changes {
                    let changed = try db.update(
                        "UPDATE notes SET blob = ?, dirty = 1, revision = revision + 1, edited_at = COALESCE(?, edited_at) "
                            + "WHERE id = ? AND blob = ?",
                        bind: {
                            bindBlob(in: $0, at: 1, value: change.blob)
                            bindInt(in: $0, at: 2, value: editedAt)
                            bindText(in: $0, at: 3, value: change.id)
                            bindBlob(in: $0, at: 4, value: change.expected)
                        }
                    )
                    if changed == 1 {
                        written.append(change.id)
                    }
                }
                return written
            }
        }
    }

    public func deleteNote(id: String, now: Int) throws {
        try database.withLock { db in
            guard let note = try db.readNote(id: id) else {
                throw LocalStoreError.unexpectedState("deleteNote on missing note \(id)")
            }
            try db.delete(note, now: now)
        }
    }

    @discardableResult
    public func discardEmptyNote(id: String, now: Int) throws -> Bool {
        try database.withLock { db in
            guard let note = try db.readNote(id: id), note.text == "", !note.isDeleted else { return false }
            try db.delete(note, now: now)
            return true
        }
    }

    public func restore(_ note: Note) throws {
        try database.withLock { db in
            try db.update(
                """
                INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision)
                  VALUES (?, ?, ?, ?, ?, 0, 1, 0)
                ON CONFLICT(id) DO UPDATE SET
                  text = excluded.text, blob = excluded.blob, deleted = 0, dirty = 1,
                  base_version = excluded.base_version, edited_at = excluded.edited_at,
                  revision = notes.revision + 1
                """,
                bind: {
                    bindText(in: $0, at: 1, value: note.id)
                    bindText(in: $0, at: 2, value: note.text)
                    bindBlob(in: $0, at: 3, value: note.blob)
                    bindInt(in: $0, at: 4, value: note.updatedAt)
                    bindInt(in: $0, at: 5, value: note.base)
                }
            )
        }
    }

    func dirtyNoteIDs() throws -> [String] {
        try database.withLock { db in
            try db.rows(
                "SELECT id FROM notes WHERE dirty = 1 ORDER BY edited_at, id",
                read: { columnText(from: $0, at: 0) }
            )
        }
    }

    func pullPoint() throws -> PullPoint {
        try database.withLock { db in
            var state: [String: String] = [:]
            for (key, value) in try db.rows(
                "SELECT key, value FROM sync_state",
                read: { (columnText(from: $0, at: 0), columnText(from: $0, at: 1)) }
            ) {
                state[key] = value
            }
            return PullPoint(
                resume: state[Self.resumeKey].flatMap { Int($0) } ?? 0,
                epoch: state[Self.epochKey],
                isResyncing: state[Self.resyncKey] == "1")
        }
    }

    func notes(ids: [String]) throws -> [String: Note] {
        guard !ids.isEmpty else { return [:] }
        return try database.withLock { db in
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
            let found = try db.rows(
                "SELECT \(Self.noteColumns) FROM notes WHERE id IN (\(placeholders))",
                read: Self.readNote,
                bind: { stmt in
                    for (index, id) in ids.enumerated() {
                        bindText(in: stmt, at: Int32(index + 1), value: id)
                    }
                }
            )
            return Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    func writePushAnswer(_ write: PushWrite, for note: Note) throws {
        try database.withLock { db in
            try db.transaction {
                switch write {
                case .clean(let base):
                    let cleaned = try db.update(
                        "UPDATE notes SET base_version = ?, dirty = 0 WHERE id = ? AND revision = ?",
                        bind: {
                            bindInt(in: $0, at: 1, value: base)
                            bindText(in: $0, at: 2, value: note.id)
                            bindInt(in: $0, at: 3, value: note.revision)
                        }
                    )
                    if cleaned == 0 {
                        try db.update(
                            "UPDATE notes SET base_version = ? WHERE id = ? AND base_version = ?",
                            bind: {
                                bindInt(in: $0, at: 1, value: base)
                                bindText(in: $0, at: 2, value: note.id)
                                bindInt(in: $0, at: 3, value: note.base)
                            }
                        )
                        if note.base == 0 {
                            try db.update(
                                """
                                INSERT INTO notes (id, edited_at, base_version, deleted, dirty, revision)
                                  SELECT ?, ?, ?, 1, 1, 0 WHERE NOT EXISTS (SELECT 1 FROM notes WHERE id = ?)
                                """,
                                bind: {
                                    bindText(in: $0, at: 1, value: note.id)
                                    bindInt(in: $0, at: 2, value: note.updatedAt)
                                    bindInt(in: $0, at: 3, value: base)
                                    bindText(in: $0, at: 4, value: note.id)
                                }
                            )
                        }
                    }
                case .rebase(let base):
                    try db.update(
                        "UPDATE notes SET base_version = ? WHERE id = ? AND revision = ?",
                        bind: {
                            bindInt(in: $0, at: 1, value: base)
                            bindText(in: $0, at: 2, value: note.id)
                            bindInt(in: $0, at: 3, value: note.revision)
                        }
                    )
                case .resurrect(let content, let base, let updatedAt):
                    try db.update(
                        """
                        UPDATE notes SET text = ?, blob = ?, deleted = 0, dirty = 0,
                          base_version = ?, edited_at = ? WHERE id = ? AND revision = ?
                        """,
                        bind: {
                            bindText(in: $0, at: 1, value: content.text)
                            bindBlob(in: $0, at: 2, value: content.blob)
                            bindInt(in: $0, at: 3, value: base)
                            bindInt(in: $0, at: 4, value: updatedAt)
                            bindText(in: $0, at: 5, value: note.id)
                            bindInt(in: $0, at: 6, value: note.revision)
                        }
                    )
                case .remove:
                    try db.update(
                        "DELETE FROM notes WHERE id = ? AND revision = ?",
                        bind: {
                            bindText(in: $0, at: 1, value: note.id)
                            bindInt(in: $0, at: 2, value: note.revision)
                        }
                    )
                case .rebaseWithCopy(let base, let copy):
                    let rebased = try db.update(
                        "UPDATE notes SET base_version = ? WHERE id = ? AND revision = ?",
                        bind: {
                            bindInt(in: $0, at: 1, value: base)
                            bindText(in: $0, at: 2, value: note.id)
                            bindInt(in: $0, at: 3, value: note.revision)
                        }
                    )
                    if rebased == 1 {
                        try db.update(
                            "INSERT INTO notes (id, text, edited_at, base_version, deleted, dirty, revision) VALUES (?, ?, ?, 0, 0, 1, 0)",
                            bind: {
                                bindText(in: $0, at: 1, value: copy.id)
                                bindText(in: $0, at: 2, value: copy.text)
                                bindInt(in: $0, at: 3, value: copy.updatedAt)
                            }
                        )
                    }
                }
            }
        }
    }

    /// The number of notes the page left dirty: rebased over a restored server's older row, or swept at a resync's end.
    @discardableResult
    func writePullPage(writes: [RowWrite], resume: Int, epoch: String, resync: ResyncWrite) throws -> Int {
        try database.withLock { db in
            var markedDirty = 0
            try db.transaction {
                for write in writes {
                    switch write {
                    case .insert(let id, let content, let base, let updatedAt):
                        try db.update(
                            "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES (?, ?, ?, ?, ?, 0, 0, 0)",
                            bind: {
                                bindText(in: $0, at: 1, value: id)
                                bindText(in: $0, at: 2, value: content.text)
                                bindBlob(in: $0, at: 3, value: content.blob)
                                bindInt(in: $0, at: 4, value: updatedAt)
                                bindInt(in: $0, at: 5, value: base)
                            }
                        )
                    case .replace(let id, let revision, let content, let base, let updatedAt):
                        try db.update(
                            """
                            UPDATE notes SET text = ?, blob = ?, deleted = 0, dirty = 0,
                              base_version = ?, edited_at = ? WHERE id = ? AND revision = ?
                            """,
                            bind: {
                                bindText(in: $0, at: 1, value: content.text)
                                bindBlob(in: $0, at: 2, value: content.blob)
                                bindInt(in: $0, at: 3, value: base)
                                bindInt(in: $0, at: 4, value: updatedAt)
                                bindText(in: $0, at: 5, value: id)
                                bindInt(in: $0, at: 6, value: revision)
                            }
                        )
                    case .rebase(let id, let revision, let base):
                        markedDirty += try db.update(
                            "UPDATE notes SET dirty = 1, base_version = ? WHERE id = ? AND revision = ?",
                            bind: {
                                bindInt(in: $0, at: 1, value: base)
                                bindText(in: $0, at: 2, value: id)
                                bindInt(in: $0, at: 3, value: revision)
                            }
                        )
                    case .remove(let id, let revision):
                        try db.update(
                            "DELETE FROM notes WHERE id = ? AND revision = ?",
                            bind: {
                                bindText(in: $0, at: 1, value: id)
                                bindInt(in: $0, at: 2, value: revision)
                            }
                        )
                    }
                }
                switch resync {
                case .none:
                    break
                case .started(let ids):
                    try db.update("DELETE FROM resync_seen")
                    try db.setSyncValue(forKey: Self.resyncKey, value: "1")
                    try db.recordSeen(ids)
                case .continued(let ids):
                    try db.recordSeen(ids)
                case .ended(let ids):
                    try db.recordSeen(ids)
                    markedDirty += try db.sweep()
                case .startedAndEnded(let ids):
                    try db.update("DELETE FROM resync_seen")
                    try db.recordSeen(ids)
                    markedDirty += try db.sweep()
                }
                try db.setSyncValue(forKey: Self.resumeKey, value: String(resume))
                try db.setSyncValue(forKey: Self.epochKey, value: epoch)
            }
            return markedDirty
        }
    }

    fileprivate static func readNote(from stmt: OpaquePointer) -> Note {
        Note(
            id: columnText(from: stmt, at: 0),
            text: columnTextOrNil(from: stmt, at: 1),
            updatedAt: columnInt(from: stmt, at: 3),
            blob: columnBlobOrNil(from: stmt, at: 2),
            isDeleted: columnInt(from: stmt, at: 5) == 1,
            base: columnInt(from: stmt, at: 4),
            isDirty: columnInt(from: stmt, at: 6) == 1,
            revision: columnInt(from: stmt, at: 7)
        )
    }
}

/// The store's one SQLite connection, each use under one lock.
///
/// `@unchecked`: OpaquePointer is not Sendable, and the lock serializes every use of the handle.
private struct LockedConnection: @unchecked Sendable {
    private let connection: Connection
    private let lock = NSLock()

    init(path: URL) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(path.path, &db, flags, nil) == SQLITE_OK, let opened = db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close_v2(db)
            throw LocalStoreError.sqlite("open \(path.path): \(message)")
        }
        connection = Connection(handle: opened)
    }

    /// Closes the connection; `_v2` closes it once its last statement is finalized.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        sqlite3_close_v2(connection.handle)
    }

    @discardableResult
    func withLock<T>(_ body: (Connection) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(connection)
    }
}

private struct Connection {
    let handle: OpaquePointer

    func createSchema() throws {
        try exec(
            """
            BEGIN IMMEDIATE;
            \(LocalStore.schema);
            CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE resync_seen (id TEXT PRIMARY KEY);
            CREATE INDEX notes_list ON notes(deleted, edited_at DESC);
            CREATE INDEX notes_push ON notes(dirty, edited_at);
            PRAGMA user_version = \(LocalStore.fileVersion);
            COMMIT;
            """)
    }

    func rebuild() throws {
        // `blob` exists only in a file a build that knew locking had opened.
        let columns = try tableColumns("notes")
        let blobExpression = columns.contains("blob") ? "blob" : "NULL"
        let newTable = LocalStore.schema.replacingOccurrences(
            of: "CREATE TABLE notes (", with: "CREATE TABLE notes_new (")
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
                     deleted = 1 OR local_rev > synced_rev,
                     rowid
              FROM notes;
            DROP TABLE notes;
            ALTER TABLE notes_new RENAME TO notes;
            CREATE INDEX notes_list ON notes(deleted, edited_at DESC);
            CREATE INDEX notes_push ON notes(dirty, edited_at);
            PRAGMA user_version = \(LocalStore.fileVersion);
            COMMIT;
            """)
    }

    func readNote(id: String) throws -> Note? {
        try rows(
            "SELECT \(LocalStore.noteColumns) FROM notes WHERE id = ?",
            read: LocalStore.readNote,
            bind: { bindText(in: $0, at: 1, value: id) }
        ).first
    }

    func delete(_ note: Note, now: Int) throws {
        if note.base == 0 {
            try update("DELETE FROM notes WHERE id = ?", bind: { bindText(in: $0, at: 1, value: note.id) })
        } else {
            try update(
                """
                UPDATE notes SET deleted = 1, text = NULL, blob = NULL, dirty = 1,
                  revision = revision + 1, edited_at = ? WHERE id = ?
                """,
                bind: {
                    bindInt(in: $0, at: 1, value: now)
                    bindText(in: $0, at: 2, value: note.id)
                }
            )
        }
    }

    func recordSeen(_ ids: [String]) throws {
        for id in ids {
            try update("INSERT OR REPLACE INTO resync_seen (id) VALUES (?)", bind: { bindText(in: $0, at: 1, value: id) })
        }
    }

    func sweep() throws -> Int {
        let swept = try update(
            """
            UPDATE notes SET dirty = 1, base_version = 0
            WHERE deleted = 0 AND base_version > 0 AND dirty = 0
              AND id NOT IN (SELECT id FROM resync_seen)
            """)
        try update("DELETE FROM resync_seen")
        try update(
            "DELETE FROM sync_state WHERE key = ?", bind: { bindText(in: $0, at: 1, value: LocalStore.resyncKey) })
        return swept
    }

    func setSyncValue(forKey key: String, value: String) throws {
        try update(
            "INSERT INTO sync_state (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            bind: {
                bindText(in: $0, at: 1, value: key)
                bindText(in: $0, at: 2, value: value)
            }
        )
    }

    func tableExists(_ name: String) throws -> Bool {
        try !rows(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
            read: { columnInt(from: $0, at: 0) },
            bind: { bindText(in: $0, at: 1, value: name) }
        ).isEmpty
    }

    func tableColumns(_ name: String) throws -> [String] {
        try rows(
            "PRAGMA table_info(\(name))",
            read: { columnText(from: $0, at: 1) }
        )
    }

    func scalarInt(_ sql: String) throws -> Int {
        try rows(sql, read: { columnInt(from: $0, at: 0) }).first ?? 0
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try exec("COMMIT")
            return result
        } catch {
            // The first error is the one to report; a failed rollback is left to SQLite's own recovery.
            try? exec("ROLLBACK")
            throw error
        }
    }

    func exec(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(error)
            throw LocalStoreError.sqlite("\(message): \(sql)")
        }
    }

    private func prepare(_ sql: String, bind: (OpaquePointer) throws -> Void) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            throw LocalStoreError.sqlite("\(String(cString: sqlite3_errmsg(handle))): \(sql)")
        }
        do {
            try bind(prepared)
        } catch {
            sqlite3_finalize(prepared)
            throw error
        }
        return prepared
    }

    func rows<T>(_ sql: String, read: (OpaquePointer) throws -> T, bind: (OpaquePointer) throws -> Void = { _ in })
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
            throw LocalStoreError.sqlite("\(String(cString: sqlite3_errmsg(handle))): \(sql)")
        }
        return result
    }

    @discardableResult
    func update(_ sql: String, bind: (OpaquePointer) throws -> Void = { _ in }) throws -> Int {
        let stmt = try prepare(sql, bind: bind)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LocalStoreError.sqlite("\(String(cString: sqlite3_errmsg(handle))): \(sql)")
        }
        return Int(sqlite3_changes(handle))
    }
}
