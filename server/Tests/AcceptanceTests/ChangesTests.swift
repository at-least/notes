import Foundation
import NotesStore
import ServerTestSupport
import Testing

private func changePage(_ answer: Answer) throws -> ChangesAnswer {
  try #require(answer.decoded(ChangesAnswer.self), "changes: \(answer.text)")
}

private func object(_ answer: Answer) throws -> [String: Any] {
  try #require(
    try JSONSerialization.jsonObject(with: answer.body) as? [String: Any],
    "not a JSON object: \(answer.text)")
}

@Test func emptyBlobWithLiveNoteIs400() async throws {
  try await withServer { s in
    let answer = try await s.client.putNote(id: noteA, base: [:], blob: Data())
    #expect(answer.status == 400, "\(answer.status) \(answer.text)")
    #expect(answer.refusal == "blob must not be empty", "\(answer.status) \(answer.text)")
  }
}

@Test func blobDeletedMismatchIs400() async throws {
  try await withServer { s in
    for body in [
      try noteBody(base: [:], deleted: false, blob: nil),
      try noteBody(base: [:], deleted: true, blob: blobOf("x")),
    ] {
      let answer = try await s.client.send("PUT", "/v1/notes/\(noteA)", body: body)
      #expect(answer.status == 400, "\(answer.status) \(answer.text)")
      #expect(
        answer.refusal == "blob must be null exactly when deleted is true",
        "\(answer.status) \(answer.text)")
    }
  }
}

@Test func badIDsAre400() async throws {
  try await withServer { s in
    let upper = noteA.uppercased()
    for id in [
      upper, "0B79EC50" + noteA.dropFirst(8), "short", String(noteA.prefix(35)), "not-a-uuid",
      "xx" + noteA, noteA + "yy",
    ] {
      let body = try noteBody(base: [:], deleted: false, blob: blobOf("x"))
      let answer = try await s.client.send("PUT", "/v1/notes/\(id)", body: body)
      #expect(answer.status == 400, "\(id): \(answer.status) \(answer.text)")
      #expect(
        answer.refusal == "id must be a lowercase UUID", "\(id): \(answer.status) \(answer.text)")
    }
  }
}

private let sinceRefusal =
  "since must be a non-negative integer that 64 bits hold, in the digits 0-9 alone"

@Test func changesRequiresSince() async throws {
  try await withServer { s in
    for (path, message) in [
      ("/v1/changes", "since is required"),
      ("/v1/changes?since=-1", sinceRefusal),
      ("/v1/changes?since=abc", sinceRefusal),
      ("/v1/changes?since=1x", sinceRefusal),
      ("/v1/changes?since=", sinceRefusal),
      ("/v1/changes?since=9223372036854775808", sinceRefusal),
    ] {
      let answer = try await s.client.send("GET", path)
      #expect(answer.status == 400, "\(path): \(answer.status) \(answer.text)")
      #expect(answer.refusal == message, "\(path): \(answer.status) \(answer.text)")
    }
  }
}

/// Each of the two is a number that is not below 0, and is refused for its sign.
@Test func changesRefusesASignedSince() async throws {
  try await withServer { s in
    for since in ["+5", "-0"] {
      let answer = try await s.client.send("GET", "/v1/changes?since=\(since)")
      #expect(answer.status == 400, "\(since): \(answer.status) \(answer.text)")
      #expect(
        answer.refusal == sinceRefusal, "\(since): \(answer.text)")
    }
  }
}

@Test func changesPaging() async throws {
  try await withServer { s in
    let c = s.client
    for i in 0..<1200 {
      let id = noteID(i)
      #expect(
        try await c.putNote(id: id, base: [:], blob: blobOf("x")).status == 200, "create \(i)")
    }
    var since: Int64 = 0
    var total = 0
    for page in 0...6 {
      let answer = try changePage(try await c.changes(since: since))
      #expect(answer.notes.count <= 500, "page \(page) has \(answer.notes.count) notes")
      total += answer.notes.count
      since = answer.next
      if !answer.more { break }
    }
    #expect(total == 1200)
    for path in [
      "/v1/changes?since=0", "/v1/changes?since=0&limit=5", "/v1/changes?since=0&limit=abc",
    ] {
      let answer = try changePage(try await c.send("GET", path))
      #expect(
        answer.notes.count == 500, "\(path): \(answer.notes.count) notes, more \(answer.more)")
      #expect(answer.more, "\(path): \(answer.notes.count) notes, more \(answer.more)")
    }
  }
}

@Test func partialPageSaysNoMore() async throws {
  try await withServer { s in
    _ = try await s.client.putNote(id: noteA, base: [:], blob: blobOf("x"))
    _ = try await s.client.putNote(id: noteB, base: [:], blob: blobOf("x"))
    #expect(try changePage(try await s.client.changes(since: 0)).more == false)
  }
}

@Test func emptyChangesPageKeepsSince() async throws {
  try await withServer { s in
    _ = try await s.client.putNote(id: noteA, base: [:], blob: blobOf("x"))
    let page = try changePage(try await s.client.changes(since: 50))
    #expect(page.notes.isEmpty)
    #expect(page.next == 50)
    #expect(!page.more)
    let past32Bits: Int64 = 5_000_000_000
    let far = try changePage(try await s.client.changes(since: past32Bits))
    #expect(far.notes.isEmpty)
    #expect(far.next == past32Bits)
    #expect(!far.more)
  }
}

@Test func changesRowsCarryNoSeq() async throws {
  try await withServer { s in
    _ = try await s.client.putNote(id: noteA, base: [:], blob: blobOf("x"))
    let body = try object(try await s.client.changes(since: 0))
    let notes = try #require(body["notes"] as? [[String: Any]])
    let row = try #require(notes.first)
    #expect(!row.keys.contains("seq"), "\(row.keys.sorted()): next is the cursor")
    #expect(Set(row.keys) == ["id", "versions", "deleted", "blob", "updated_at"])
  }
}

@Test func epochIsSixteenBytesAsHex() async throws {
  try await withServer { s in
    let epoch = try changePage(try await s.client.changes(since: 0)).epoch
    #expect(epoch.count == 32, "\(epoch) is \(epoch.count) chars")
    #expect(epoch.allSatisfy { "0123456789abcdef".contains($0) })
  }
}

@Test func epochChangesOnRestart() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let firstEpoch = try await withServer(database: path) { s in
      try changePage(try await s.client.changes(since: 0)).epoch
    }
    let secondEpoch = try await withServer(database: path) { s in
      try changePage(try await s.client.changes(since: 0)).epoch
    }
    #expect(!firstEpoch.isEmpty)
    #expect(secondEpoch != firstEpoch, "\(firstEpoch) repeated across restarts")
  }
}
