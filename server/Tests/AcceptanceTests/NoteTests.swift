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

extension ServerAcceptance {
  @Test func updateWithMatchingBaseWritesANewVersion() async throws {
    try await withServer { s in
      let c = s.client
      let v1 = try await c.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
      #expect(Array(v1.values) == [1])
      let v2 = try await c.putNote(id: noteA, base: v1, blob: blobOf("v2")).versions()
      #expect(v2.keys == v1.keys, "one start of the server is one epoch: \(v1), \(v2)")
      #expect(Array(v2.values) == [2])
    }
  }

  @Test func aVersionIsNamedByTheEpochThePagesOfChangesName() async throws {
    try await withServer { s in
      let versions = try await s.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
      let page = try #require(try await s.client.changes(since: 0).decoded(ChangesAnswer.self))
      #expect(versions == [page.epoch: 1])
      #expect(page.notes.first?.versions == versions)
    }
  }

  @Test func staleBaseConflictsWithCurrentRow() async throws {
    try await withServer { s in
      let c = s.client
      let v1 = try await c.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
      let v2 = try await c.putNote(id: noteA, base: v1, blob: blobOf("v2")).versions()
      let answer = try await c.putNote(id: noteA, base: v1, blob: blobOf("v3"))
      #expect(answer.status == 409, "stale base")
      let current = try #require(
        answer.decoded(ConflictAnswer.self)?.current, "current: \(answer.text)")
      #expect(current.versions == v2)
      #expect(current.blob == blobOf("v2"))
    }
  }

  @Test func recreateWithAnEmptyBaseConflicts() async throws {
    try await withServer { s in
      let c = s.client
      let v1 = try await c.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
      let answer = try await c.putNote(id: noteA, base: [:], blob: blobOf("v2"))
      #expect(answer.status == 409, "recreate with an empty base")
      #expect(
        answer.decoded(ConflictAnswer.self)?.current.versions == v1, "current: \(answer.text)")
    }
  }

  @Test func recreateOverATombstoneConflictsWithIt() async throws {
    try await withServer { s in
      let c = s.client
      let v1 = try await c.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
      let v2 = try await c.deleteNote(id: noteA, base: v1).versions()
      let answer = try await c.putNote(id: noteA, base: [:], blob: blobOf("again"))
      #expect(answer.status == 409, "create over the tombstone")
      let current = try #require(
        answer.decoded(ConflictAnswer.self)?.current, "current: \(answer.text)")
      #expect(current.versions == v2)
      #expect(current.deleted)
      #expect(current.blob == nil)
      let raw = try object(answer)
      let currentObject = try #require(raw["current"] as? [String: Any], "\(answer.text)")
      #expect(
        currentObject["blob"] is NSNull, "the tombstone's row carries no null blob: \(answer.text)")
    }
  }

  @Test func deletedNoteComesBackAtItsNextVersion() async throws {
    try await withServer { s in
      let c = s.client
      let v1 = try await c.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
      let v2 = try await c.deleteNote(id: noteA, base: v1).versions()
      let v3 = try await c.putNote(id: noteA, base: v2, blob: blobOf("again")).versions()
      #expect(Array(v3.values) == [3])
      let row = try onlyRow(try await c.changes(since: 0))
      #expect(row.deleted == false)
      #expect(row.versions == v3)
      #expect(row.blob == blobOf("again"))
    }
  }

  /// The body as a JSON object, where a missing key and null differ.
  private func object(_ answer: Answer) throws -> [String: Any] {
    try #require(
      try JSONSerialization.jsonObject(with: answer.body) as? [String: Any],
      "not a JSON object: \(answer.text)")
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
      let v1 = try await c.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
      let v2 = try await c.deleteNote(id: noteA, base: v1).versions()
      // The app refuses a row whose blob key is missing: null is sent under the key.
      let changes = try await c.changes(since: 0)
      let row = try onlyRow(changes)
      #expect(row.deleted)
      #expect(row.blob == nil)
      #expect(row.versions == v2)
      let raw = try onlyRowObject(changes)
      #expect(raw["blob"] is NSNull, "the tombstone's row carries no null blob: \(changes.text)")
    }
  }

  @Test func deleteStampsUpdatedAt() async throws {
    let stamps = Stamps(from: 1_700_000_000_000)
    let now: @Sendable () -> Int64 = { stamps.stamp() }
    try await withServer(now: now) { s in
      let c = s.client
      let v1 = try await c.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
      _ = try await c.deleteNote(id: noteA, base: v1).versions()
      #expect(
        try await readUpdatedAt(c, id: noteA) == 1_700_000_000_002, "the deleted row's updated_at")
    }
  }

  @Test func liveNoteReadsDeletedFalse() async throws {
    try await withServer { s in
      _ = try await s.client.putNote(id: noteA, base: [:], blob: blobOf("x"))
      #expect(try onlyRow(try await s.client.changes(since: 0)).deleted == false)
    }
  }
}
