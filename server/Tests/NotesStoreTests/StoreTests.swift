import Foundation
import NotesStore
import OneSQLite
import ServerTestSupport
import Testing

private let noteA = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
private let noteB = "0b79ec50-2222-4fbd-8654-4566a6b1a222"

private func blobOf(_ text: String) -> Data {
  Data(text.utf8)
}

/// Puts a note into `store` made from `base`, and returns the versions it was saved as.
private func save(
  _ store: Store, _ id: String, from base: SavedVersions, _ content: NoteContent, now: Int64 = 0
) async throws -> SavedVersions {
  let result = try await store.putNote(
    id: id, base: base, sameAsBase: false, content: content, actedOn: Epoch("e"), epoch: Epoch("e"),
    now: now)
  guard case .written(let versions) = result else {
    throw NotWritten(description: "\(id) from \(base.json): \(result)")
  }
  return versions
}

private struct NotWritten: Error, CustomStringConvertible {
  var description: String
}

/// Runs `test` over a store on a new database, closed once `test` returns or throws, before its folder is removed.
private func withStore(_ test: (_ store: Store, _ path: String) async throws -> Void) async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await withStore(onANewDatabaseAt: path) { store in try await test(store, path) }
  }
}

private struct Revision: Equatable {
  var saveNumber: Int64
  var deleted: Bool
  var blob: Data?
  var createdAt: Int64
}

/// The store's file, read from outside the store in a write.
private func readInAWrite(
  _ path: String, _ read: @escaping @Sendable (SQLiteReadTx) throws -> String
) async throws
  -> String
{
  let db = try SQLiteDatabase(path: path, file: .mustExist)
  do {
    let value: String = try await db.write(read)
    await closeAndSeeItClosed(db)
    return value
  } catch {
    await closeAndSeeItClosed(db)
    throw error
  }
}

/// The rows of `revisions` for a note, oldest save first.
private func revisions(of note: String, in path: String) async throws -> [Revision] {
  let db = try SQLiteDatabase(path: path, file: .mustExist)
  do {
    let rows: [Revision] = try await db.read { tx in
      try tx.rows(
        "SELECT save_number, deleted, blob, created_at FROM revisions WHERE note_id = \(note) ORDER BY save_number"
      )
      .map { row in
        let saveNumber: Int64 = try row["save_number"]
        let deleted: Bool = try row["deleted"]
        let blob: Data? = try row["blob"]
        let createdAt: Int64 = try row["created_at"]
        return Revision(saveNumber: saveNumber, deleted: deleted, blob: blob, createdAt: createdAt)
      }
    }
    await closeAndSeeItClosed(db)
    return rows
  } catch {
    await closeAndSeeItClosed(db)
    throw error
  }
}

@Test func eachWriteStoresItsRevision() async throws {
  try await withStore { store, path in
    let v1 = try await save(store, noteA, from: .none, .living(blobOf("v1")), now: 1000)
    let v2 = try await save(store, noteA, from: v1, .living(blobOf("v2")), now: 2000)
    _ = try await save(store, noteA, from: v2, .deleted, now: 3000)
    #expect(
      try await revisions(of: noteA, in: path) == [
        Revision(saveNumber: 1, deleted: false, blob: blobOf("v1"), createdAt: 1000),
        Revision(saveNumber: 2, deleted: false, blob: blobOf("v2"), createdAt: 2000),
        Revision(saveNumber: 3, deleted: true, blob: nil, createdAt: 3000),
      ])
  }
}

@Test func putNoteRefusesAnEmptyBlob() async throws {
  try await withStore { store, _ async throws in
    await #expect(throws: StoreError.emptyBlob) {
      try await save(store, noteA, from: .none, .living(Data()))
    }
    #expect(try await store.changes(since: 0).notes.isEmpty, "a refused put left a note")
  }
}

@Test func putKeyringRefusesAnEmptyBlob() async throws {
  try await withStore { store, _ async throws in
    await #expect(throws: StoreError.emptyBlob) {
      try await store.putKeyring(base: 0, blob: Data(), actedOn: Epoch("e"), epoch: Epoch("e"))
    }
    #expect(try await store.keyring() == nil, "a refused put left a keyring")
  }
}

@Test func eachWriteTakesASeqAboveEveryEarlierOne() async throws {
  try await withStore { store, _ in
    var last: Int64 = 0
    let x = NoteContent.living(blobOf("x"))
    var saved = [noteA: SavedVersions.none, noteB: SavedVersions.none]
    for (id, content) in [
      (noteA, x), (noteB, x), (noteA, x), (noteA, x), (noteB, .deleted), (noteB, x),
    ] {
      let versions = try await save(store, id, from: try #require(saved[id]), content)
      saved[id] = versions
      let after = try await store.changes(since: last)
      try #require(
        after.notes.count == 1, "changes(\(last)) after \(id): \(after.notes.count) rows")
      #expect(after.notes[0].id == id)
      #expect(after.notes[0].versions == versions)
      #expect(after.next > last)
      last = after.next
    }
  }
}

/// A put back raises the note's save number, the key of its revisions, and leaves its versions as they are.
@Test func aPutBackStoresItsRevisionAndTheSaveAfterItAnother() async throws {
  try await withStore { store, path in
    let base = try JSONDecoder().decode(SavedVersions.self, from: Data(#"{"lost":4}"#.utf8))
    for now in [Int64(1000), 2000] {
      let back = try await store.putNote(
        id: noteA, base: base, sameAsBase: true, content: .living(blobOf("v4")),
        actedOn: Epoch("e"), epoch: Epoch("e"), now: now)
      guard case .written(base) = back else {
        Issue.record(
          "putNote(sameAsBase: true) at \(now) gave \(back), wanted .written with the versions of its base, \(base.json)"
        )
        return
      }
    }
    let next = try await save(store, noteA, from: base, .living(blobOf("v5")), now: 3000)
    #expect(next.json == #"{"e":3,"lost":4}"#)
    #expect(
      try await revisions(of: noteA, in: path) == [
        Revision(saveNumber: 1, deleted: false, blob: blobOf("v4"), createdAt: 1000),
        Revision(saveNumber: 2, deleted: false, blob: blobOf("v4"), createdAt: 2000),
        Revision(saveNumber: 3, deleted: false, blob: blobOf("v5"), createdAt: 3000),
      ])
  }
}

@Test func aStoreKeepsAWal() async throws {
  try await withStore { _, path in
    // OneSQLite answers the journal mode of a write alone: a read's connection is set to read only
    let mode: String = try await readInAWrite(path) { tx in
      let value: String = try tx.value("PRAGMA journal_mode") ?? ""
      return value
    }
    #expect(mode == "wal")
  }
}

@Test func aStoreRefusesADatabaseItCannotOpen() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("missing/notes.db").path
    do {
      try await withStore(at: path) { _ in
        Issue.record(
          "withStore ran its body for \(path), whose folder is not there, wanted an error that names the path"
        )
      }
    } catch {
      #expect("\(error)".contains(path), "the error names the database's path: \(error)")
    }
  }
}

@Test func aTemporaryFolderIsGoneOnceItsTestReturnsOrThrows() async throws {
  struct Thrown: Error {}
  var folders: [URL] = []
  for error in [nil, Thrown()] {
    do {
      try await withTemporaryFolder { folder in
        folders.append(folder)
        try Data("left".utf8).write(to: folder.appendingPathComponent("left"))
        if let error { throw error }
      }
      #expect(error == nil, "what the test threw was lost")
    } catch is Thrown {}
  }
  #expect(folders.count == 2)
  for folder in folders {
    #expect(!FileManager.default.fileExists(atPath: folder.path), "\(folder.path) was left behind")
  }
}

/// Each folder on the way is asked for itself, as Foundation's own ways to a real path leave macOS's link `/var` in it.
@Test func noLinkIsOnThePathOfATemporaryFolder() async throws {
  try await withTemporaryFolder { folder in
    let file = folder.appendingPathComponent("a file")
    try Data().write(to: file)
    var path = file.path
    while path != "/" {
      let type = try FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType
      #expect(
        type == (path == file.path ? .typeRegular : .typeDirectory),
        "withTemporaryFolder gave a path through a link, which is \(path): it is to give the real one"
      )
      path = (path as NSString).deletingLastPathComponent
    }
  }
}
