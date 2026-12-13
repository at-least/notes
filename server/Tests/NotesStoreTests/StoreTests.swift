import Foundation
import NotesStore
import OneDB
import Testing

private let noteA = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
private let noteB = "0b79ec50-2222-4fbd-8654-4566a6b1a222"

private func blobOf(_ text: String) -> Data {
    Data(text.utf8)
}

private func newDatabasePath() throws -> String {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("notes-store-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent("notes.db").path
}

private struct Revision: Equatable {
    var version: Int64
    var deleted: Bool
    var blob: Data?
    var createdAt: Int64
}

/// The store's file, read from outside the store in a write.
private func readInAWrite(_ path: String, _ read: @escaping @Sendable (SQLiteReadTx) throws -> String) async throws
    -> String
{
    let db = try SQLiteDatabase(path: path, file: .mustExist)
    do {
        let value: String = try await db.write(read)
        await db.close()
        return value
    } catch {
        await db.close()
        throw error
    }
}

/// The rows of `revisions` for a note, oldest version first.
private func revisions(of note: String, in path: String) async throws -> [Revision] {
    let db = try SQLiteDatabase(path: path, file: .mustExist)
    do {
        let rows: [Revision] = try await db.read { tx in
            try tx.rows("SELECT version, deleted, blob, created_at FROM revisions WHERE note_id = \(note) ORDER BY version")
                .map { row in
                    let version: Int64 = try row["version"]
                    let deleted: Bool = try row["deleted"]
                    let blob: Data? = try row["blob"]
                    let createdAt: Int64 = try row["created_at"]
                    return Revision(version: version, deleted: deleted, blob: blob, createdAt: createdAt)
                }
        }
        await db.close()
        return rows
    } catch {
        await db.close()
        throw error
    }
}

@Test func eachWriteStoresItsRevision() async throws {
    let path = try newDatabasePath()
    let store = try await Store(path: path)
    _ = try await store.putNote(id: noteA, base: 0, blob: blobOf("v1"), now: 1000)
    _ = try await store.putNote(id: noteA, base: 1, blob: blobOf("v2"), now: 2000)
    _ = try await store.deleteNote(id: noteA, base: 2, now: 3000)
    #expect(
        try await revisions(of: noteA, in: path) == [
            Revision(version: 1, deleted: false, blob: blobOf("v1"), createdAt: 1000),
            Revision(version: 2, deleted: false, blob: blobOf("v2"), createdAt: 2000),
            Revision(version: 3, deleted: true, blob: nil, createdAt: 3000),
        ])
}

@Test func putNoteRefusesAnEmptyBlob() async throws {
    let store = try await Store(path: newDatabasePath())
    await #expect(throws: StoreError.emptyBlob) {
        try await store.putNote(id: noteA, base: 0, blob: Data(), now: 0)
    }
    #expect(try await store.changes(since: 0).isEmpty, "a refused put left a note")
}

@Test func putKeyringRefusesAnEmptyBlob() async throws {
    let store = try await Store(path: newDatabasePath())
    await #expect(throws: StoreError.emptyBlob) { try await store.putKeyring(base: 0, blob: Data()) }
    #expect(try await store.keyring() == nil, "a refused put left a keyring")
}

@Test func eachWriteTakesASeqAboveEveryEarlierOne() async throws {
    let store = try await Store(path: newDatabasePath())
    var last: Int64 = 0
    for write in [
        (id: noteA, base: Int64(0), deleted: false), (id: noteB, base: Int64(0), deleted: false),
        (id: noteA, base: Int64(1), deleted: false), (id: noteA, base: Int64(2), deleted: false),
        (id: noteB, base: Int64(1), deleted: true), (id: noteB, base: Int64(2), deleted: false),
    ] {
        let result =
            write.deleted
            ? try await store.deleteNote(id: write.id, base: write.base, now: 0)
            : try await store.putNote(id: write.id, base: write.base, blob: blobOf("x"), now: 0)
        #expect(!result.conflict, "\(write.id) base \(write.base) was not written")
        let after = try await store.changes(since: last)
        try #require(after.count == 1, "changes(\(last)) after \(write.id) base \(write.base): \(after.count) rows")
        #expect(after[0].id == write.id && after[0].version == write.base + 1 && after[0].seq > last)
        last = after[0].seq
    }
}

@Test func aStoreKeepsAWal() async throws {
    let path = try newDatabasePath()
    _ = try await Store(path: path)
    // OneDB answers the journal mode of a write alone: a read's connection is set to read only
    let mode: String = try await readInAWrite(path) { tx in
        let value: String = try tx.value("PRAGMA journal_mode") ?? ""
        return value
    }
    #expect(mode == "wal")
}

@Test func aStoreRefusesADatabaseItCannotOpen() async throws {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("notes-store-\(UUID().uuidString)/missing/notes.db").path
    do {
        _ = try await Store(path: path)
        Issue.record("a store opened a database in a folder that does not exist")
    } catch {
        #expect("\(error)".contains(path), "the error names the database's path: \(error)")
    }
}
