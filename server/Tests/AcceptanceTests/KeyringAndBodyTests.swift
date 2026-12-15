import Foundation
import NotesHTTP
import NotesStore
import Testing

private func changePage(_ answer: Answer) throws -> ChangesAnswer {
  try #require(answer.decoded(ChangesAnswer.self), "changes: \(answer.text)")
}

private func updatedAt(_ c: Client) async throws -> Int64 {
  try #require(
    changePage(try await c.changes(since: 0)).notes.first?.updatedAt, "no row in changes")
}

@Test func keyringMissingIs404() async throws {
  try await withServer { s in
    let answer = try await s.client.send("GET", "/v1/keyring")
    #expect(answer.status == 404, "\(answer.status) \(answer.text)")
    #expect(answer.refusal == "keyring not set up", "\(answer.status) \(answer.text)")
  }
}

@Test func keyringMissingWithBaseIs400() async throws {
  try await withServer { s in
    let answer = try await s.client.putKeyring(base: 2, blob: blobOf("x"))
    #expect(answer.status == 400, "\(answer.status) \(answer.text)")
    #expect(
      answer.refusal == "base_version must be 0 when no keyring exists",
      "\(answer.status) \(answer.text)")
  }
}

@Test func keyringCreateAnswersAnEmptyObject() async throws {
  try await withServer { s in
    let created = try await s.client.putKeyring(base: 0, blob: blobOf("wrapped"))
    #expect(created.status == 200, "\(created.status) \(created.text)")
    #expect(created.text == "{}\n", "\(created.status) \(created.text)")
    #expect(try await s.client.send("GET", "/v1/keyring").decoded(KeyringRow.self)?.version == 1)
  }
}

@Test func keyringRecreateConflictsWithAnEmptyObject() async throws {
  try await withServer { s in
    _ = try await s.client.putKeyring(base: 0, blob: blobOf("wrapped"))
    let again = try await s.client.putKeyring(base: 0, blob: blobOf("again"))
    #expect(again.status == 409, "\(again.status) \(again.text)")
    #expect(again.text == "{}\n", "\(again.status) \(again.text)")
  }
}

@Test func keyringStaleBaseConflictsWithAnEmptyObject() async throws {
  try await withServer { s in
    _ = try await s.client.putKeyring(base: 0, blob: blobOf("wrapped"))
    let stale = try await s.client.putKeyring(base: 5, blob: blobOf("x"))
    #expect(stale.status == 409, "\(stale.status) \(stale.text)")
    #expect(stale.text == "{}\n", "\(stale.status) \(stale.text)")
    #expect(try await s.client.send("GET", "/v1/keyring").decoded(KeyringRow.self)?.version == 1)
  }
}

@Test func keyringGetReturnsCurrentBlob() async throws {
  try await withServer { s in
    _ = try await s.client.putKeyring(base: 0, blob: blobOf("wrapped"))
    _ = try await s.client.putKeyring(base: 1, blob: blobOf("rotated"))
    #expect(
      try await s.client.send("GET", "/v1/keyring").decoded(KeyringRow.self)
        == KeyringRow(version: 2, blob: blobOf("rotated")))
  }
}

@Test func keyringRequiresBlob() async throws {
  try await withServer { s in
    for (name, body) in [
      ("no blob", try keyringBody(base: 0, blob: nil)),
      ("an empty blob", try keyringBody(base: 0, blob: Data())),
    ] {
      let answer = try await s.client.send("PUT", "/v1/keyring", body: body)
      #expect(answer.status == 400, "\(name): \(answer.status) \(answer.text)")
      #expect(answer.refusal == "blob is required", "\(name): \(answer.status) \(answer.text)")
    }
  }
}

@Test func negativeBaseVersionIs400() async throws {
  try await withServer { s in
    let note = try await s.client.send(
      "PUT", "/v1/notes/\(noteA)", body: noteBody(base: -1, deleted: false, blob: blobOf("x")))
    #expect(note.status == 400, "note: \(note.status) \(note.text)")
    #expect(note.refusal == "base_version must be >= 0", "note: \(note.status) \(note.text)")
    let keyring = try await s.client.send(
      "PUT", "/v1/keyring", body: keyringBody(base: -1, blob: blobOf("x")))
    #expect(keyring.status == 400, "keyring: \(keyring.status) \(keyring.text)")
    #expect(
      keyring.refusal == "base_version must be >= 0", "keyring: \(keyring.status) \(keyring.text)")
  }
}

@Test func updatedAtStampsEachWrite() async throws {
  let stamps = Stamps(from: 1_700_000_000_000)
  let now: @Sendable () -> Int64 = { stamps.stamp() }
  try await withServer(now: now) { s in
    let c = s.client
    _ = try await c.putNote(id: noteA, base: 0, blob: blobOf("v1"))
    #expect(try await updatedAt(c) == 1_700_000_000_001, "the first write")
    _ = try await c.putNote(id: noteA, base: 1, blob: blobOf("v2"))
    #expect(try await updatedAt(c) == 1_700_000_000_002, "the second write")
  }
}

@Test func updatedAtIsTheWallClock() async throws {
  try await withServer { s in
    _ = try await s.client.putNote(id: noteA, base: 0, blob: blobOf("v1"))
    let stamped = try await updatedAt(s.client)
    let now = wallClock()
    #expect((now - 30_000...now + 30_000).contains(stamped), "\(stamped) against now \(now)")
  }
}

@Test func changesOrderedBySeq() async throws {
  try await withServer { s in
    let c = s.client
    _ = try await c.putNote(id: noteA, base: 0, blob: blobOf("v1"))
    _ = try await c.putNote(id: noteB, base: 0, blob: blobOf("v1"))
    // The update moves noteA past noteB: seq order and insert order differ.
    #expect(try await c.putNote(id: noteA, base: 1, blob: blobOf("v2")).status == 200, "update")
    let page = try changePage(try await c.changes(since: 0))
    #expect(page.notes.map(\.id) == [noteB, noteA])
    #expect(page.next == 3)
  }
}

@Test func badJSONIs400() async throws {
  try await withServer { s in
    for path in ["/v1/notes/\(noteA)", "/v1/keyring"] {
      let answer = try await s.client.send("PUT", path, body: Data("{oops".utf8))
      #expect(answer.status == 400, "\(path): \(answer.status) \(answer.text)")
      #expect(answer.refusal == "bad JSON body", "\(path): \(answer.status) \(answer.text)")
    }
  }
}

@Test func jsonContentType() async throws {
  try await withServer { s in
    for (path, status) in [("/v1/changes?since=0", 200), ("/v1/keyring", 404)] {
      let answer = try await s.client.send("GET", path)
      #expect(answer.status == status, "\(path): \(answer.status)")
      #expect(answer.headers["content-type"] == "application/json", "\(path): \(answer.headers)")
    }
  }
}

@Test func oneByteBlobRoundTrips() async throws {
  try await withServer { s in
    let created = try await s.client.putNote(id: noteA, base: 0, blob: blobOf("x"))
    #expect(created.status == 200, "create")
    let changes = try await s.client.changes(since: 0)
    #expect(try changePage(changes).notes.first?.blob == blobOf("x"))
  }
}

@Test func wrongMethodAndPath() async throws {
  try await withServer { s in
    for (method, path, allow) in [
      ("POST", "/v1/notes/\(noteA)", "PUT"), ("DELETE", "/v1/notes/\(noteA)", "PUT"),
      ("PUT", "/v1/changes", "GET"), ("POST", "/v1/changes", "GET"),
      ("POST", "/v1/keyring", "GET, PUT"),
      ("PUT", "/healthz", "GET"),
    ] {
      let answer = try await s.client.send(
        method, path, body: noteBody(base: 0, deleted: false, blob: blobOf("x")))
      #expect(answer.status == 405, "\(method) \(path)")
      #expect(
        answer.headers["allow"] == allow,
        "\(method) \(path): Allow \(answer.headers["allow"] ?? "none")")
      #expect(answer.text == "Method Not Allowed\n")
    }
    for path in ["/v1/nope", "/v1/notes/", "/v1/notes/\(noteA)/more", "/v1/changes/"] {
      let answer = try await s.client.send("GET", path)
      #expect(answer.status == 404, "\(path)")
      #expect(answer.text == "404 page not found\n")
    }
  }
}

@Test func aNullBodyIsABodyWithNoField() async throws {
  try await withServer { s in
    let note = try await s.client.send("PUT", "/v1/notes/\(noteA)", body: Data("null".utf8))
    #expect(note.status == 400, "a note: \(note.status) \(note.text)")
    #expect(
      note.refusal == "blob must be null exactly when deleted is true",
      "a note: \(note.status) \(note.text)")
    let keyring = try await s.client.send("PUT", "/v1/keyring", body: Data("null".utf8))
    #expect(keyring.status == 400, "a keyring: \(keyring.text)")
    #expect(keyring.refusal == "blob is required", "a keyring: \(keyring.text)")
  }
}

@Test func healthz() async throws {
  try await withServer { s in
    let answer = try await s.client.send("GET", "/healthz")
    #expect(answer.status == 200)
    #expect(answer.text == "ok\n")
  }
}
