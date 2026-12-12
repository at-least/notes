import Foundation
import NotesStore
import Testing

/// The one row of a page of changes.
private func onlyRow(_ answer: Answer) throws -> WireNote {
    let page = try #require(answer.decoded(ChangesAnswer.self), "changes: \(answer.text)")
    try #require(page.notes.count == 1, "notes: \(answer.text), want one row")
    return page.notes[0]
}

private func readUpdatedAt(_ c: Client, id: String) async throws -> Int64 {
    let page = try #require(try await c.changes(since: 0).decoded(ChangesAnswer.self))
    return try #require(page.notes.first { $0.id == id }).updatedAt
}

@Test func updateWithMatchingBaseWritesANewVersion() async throws {
    try await withServer { s in
        let c = s.client
        #expect(try await c.putNote(id: noteA, base: 0, blob: blobOf("v1")).status == 200, "create")
        let updated = try await c.putNote(id: noteA, base: 1, blob: blobOf("v2"))
        #expect(updated.status == 200, "update with the current version as base")
        #expect(updated.decoded(VersionAnswer.self)?.version == 2)
    }
}

@Test func staleBaseConflictsWithCurrentRow() async throws {
    try await withServer { s in
        let c = s.client
        _ = try await c.putNote(id: noteA, base: 0, blob: blobOf("v1"))
        _ = try await c.putNote(id: noteA, base: 1, blob: blobOf("v2"))
        let answer = try await c.putNote(id: noteA, base: 1, blob: blobOf("v3"))
        #expect(answer.status == 409, "stale base")
        let current = try #require(answer.decoded(ConflictAnswer.self)?.current, "current: \(answer.text)")
        #expect(current.version == 2)
        #expect(current.blob == blobOf("v2"))
    }
}

@Test func recreateWithBaseZeroConflicts() async throws {
    try await withServer { s in
        let c = s.client
        _ = try await c.putNote(id: noteA, base: 0, blob: blobOf("v1"))
        let answer = try await c.putNote(id: noteA, base: 0, blob: blobOf("v2"))
        #expect(answer.status == 409, "recreate with base 0")
        #expect(answer.decoded(ConflictAnswer.self)?.current?.version == 1, "current: \(answer.text)")
    }
}

@Test func recreateOverATombstoneConflictsWithIt() async throws {
    try await withServer { s in
        let c = s.client
        _ = try await c.putNote(id: noteA, base: 0, blob: blobOf("v1"))
        #expect(try await c.deleteNote(id: noteA, base: 1).status == 200, "delete")
        let answer = try await c.putNote(id: noteA, base: 0, blob: blobOf("again"))
        #expect(answer.status == 409, "create over the tombstone")
        let current = try #require(answer.decoded(ConflictAnswer.self)?.current, "current: \(answer.text)")
        #expect(current.version == 2)
        #expect(current.deleted)
        #expect(current.blob == nil)
        let raw = try object(answer)
        let currentObject = try #require(raw["current"] as? [String: Any], "\(answer.text)")
        #expect(currentObject["blob"] is NSNull, "the tombstone's row carries no null blob: \(answer.text)")
    }
}

@Test func deletedNoteComesBackAtItsNextVersion() async throws {
    try await withServer { s in
        let c = s.client
        _ = try await c.putNote(id: noteA, base: 0, blob: blobOf("v1"))
        #expect(try await c.deleteNote(id: noteA, base: 1).status == 200, "delete")
        let back = try await c.putNote(id: noteA, base: 2, blob: blobOf("again"))
        #expect(back.status == 200 && back.decoded(VersionAnswer.self)?.version == 3, "put over the tombstone: \(back.text)")
        let row = try onlyRow(try await c.changes(since: 0))
        #expect(row.deleted == false)
        #expect(row.version == 3)
        #expect(row.blob == blobOf("again"))
    }
}

@Test func missingNoteWithABaseConflictsWithNullCurrent() async throws {
    try await withServer { s in
        let c = s.client
        for deleted in [false, true] {
            let body = try noteBody(base: 5, deleted: deleted, blob: deleted ? nil : blobOf("x"))
            let answer = try await c.send("PUT", "/v1/notes/\(noteA)", body: body)
            #expect(answer.status == 409, "base 5 on a missing note (deleted \(deleted))")
            #expect(answer.holds(key: "current"), "\(answer.text): want null under the key")
            #expect(answer.decoded(ConflictAnswer.self)?.current == nil)
        }
        let page = try #require(try await c.changes(since: 0).decoded(ChangesAnswer.self))
        #expect(page.notes.isEmpty, "none after a conflicting write")
    }
}

/// The body as a JSON object, where a missing key and null differ.
private func object(_ answer: Answer) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: answer.body) as? [String: Any], "not a JSON object: \(answer.text)")
}

/// The one row of a page of changes as JSON.
private func onlyRowObject(_ answer: Answer) throws -> [String: Any] {
    let body = try object(answer)
    let notes = try #require(body["notes"] as? [[String: Any]], "notes: \(answer.text)")
    try #require(notes.count == 1, "notes: \(answer.text), want one row")
    return notes[0]
}

@Test func deleteMakesBlobNull() async throws {
    try await withServer { s in
        let c = s.client
        _ = try await c.putNote(id: noteA, base: 0, blob: blobOf("v1"))
        #expect(try await c.deleteNote(id: noteA, base: 1).status == 200, "delete")
        // The app refuses a row whose blob key is missing: null is sent under the key.
        let changes = try await c.changes(since: 0)
        let row = try onlyRow(changes)
        #expect(row.deleted)
        #expect(row.blob == nil)
        #expect(row.version == 2)
        let raw = try onlyRowObject(changes)
        #expect(raw["blob"] is NSNull, "the tombstone's row carries no null blob: \(changes.text)")
    }
}

@Test func deleteStampsUpdatedAt() async throws {
    let stamps = Stamps(from: 1_700_000_000_000)
    let now: @Sendable () -> Int64 = { stamps.stamp() }
    try await withServer(now: now) { s in
        let c = s.client
        _ = try await c.putNote(id: noteA, base: 0, blob: blobOf("v1"))
        #expect(try await c.deleteNote(id: noteA, base: 1).status == 200, "delete")
        #expect(try await readUpdatedAt(c, id: noteA) == 1_700_000_000_002, "the deleted row's updated_at")
    }
}

@Test func liveNoteReadsDeletedFalse() async throws {
    try await withServer { s in
        _ = try await s.client.putNote(id: noteA, base: 0, blob: blobOf("x"))
        #expect(try onlyRow(try await s.client.changes(since: 0)).deleted == false)
    }
}
