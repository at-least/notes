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

private let sixtyNines = String(repeating: "9", count: 60)

/// Each wrong `since`, and how its refusal names it: as it was sent, and a long one by its start. `+5` and `-0` are wrong
/// for their sign alone, `%35` as it is no digit, though it stands for one; `%FF` and `5%` stand for no text.
private let wrongSinces: [(since: String, named: String)] = [
  ("-1", "-1"),
  ("+5", "+5"),
  ("-0", "-0"),
  ("abc", "abc"),
  ("1x", "1x"),
  ("", "nothing"),
  ("9223372036854775808", "9223372036854775808"),
  ("1%0A2", "1%0A2"),
  ("%EF%BC%95", "%EF%BC%95"),
  ("%35", "%35"),
  ("%FF", "%FF"),
  ("5%", "5%"),
  ("5=6", "5=6"),
  (sixtyNines, sixtyNines),
  ("\(sixtyNines)9", "\(sixtyNines)… (61 characters)"),
]

private let mebibyte = 1 << 20

extension ServerAcceptance {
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
        try noteBody(epoch: s.client.epoch, base: [:], deleted: false, blob: nil),
        try noteBody(epoch: s.client.epoch, base: [:], deleted: true, blob: blobOf("x")),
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
        let body = try noteBody(epoch: s.client.epoch, base: [:], deleted: false, blob: blobOf("x"))
        let answer = try await s.client.send("PUT", "/v1/notes/\(id)", body: body)
        #expect(answer.status == 400, "\(id): \(answer.status) \(answer.text)")
        #expect(
          answer.refusal == "id must be a lowercase UUID", "\(id): \(answer.status) \(answer.text)")
      }
    }
  }

  @Test func changesRequiresSince() async throws {
    try await withServer { s in
      let answer = try await s.client.send("GET", "/v1/changes")
      #expect(answer.status == 400, "\(answer.status) \(answer.text)")
      #expect(answer.refusal == "since is required", "\(answer.text)")
    }
  }

  @Test(arguments: wrongSinces)
  func aWrongSinceIsRefusedWithWhatItIsToBeAndWhatWasSent(since: String, named: String) async throws
  {
    try await withServer { s in
      // On a connection of the test's own: URLSession sends no `5%` as it is written
      let answer = try await s.client.sendRaw("GET", "/v1/changes?since=\(since)")
      #expect(answer.status == 400, "\(answer.status) \(answer.text)")
      #expect(
        answer.refusal
          == "since must be from 0 to 9223372036854775807, in the digits 0-9 alone, and \(named) was sent",
        "\(answer.text)")
    }
  }

  @Test func theLargestSinceThereIsIsTaken() async throws {
    try await withServer { s in
      let page = try changePage(try await s.client.changes(since: Int64.max))
      #expect(page.next == Int64.max)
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
        // The first `since` counts, wherever it stands
        "/v1/changes?limit=5&since=0", "/v1/changes?since=0&since=9999",
      ] {
        let answer = try changePage(try await c.send("GET", path))
        #expect(
          answer.notes.count == 500, "\(path): \(answer.notes.count) notes, more \(answer.more)")
        #expect(answer.more, "\(path): \(answer.notes.count) notes, more \(answer.more)")
      }
    }
  }

  /// Every page from `since` 0 on, until one says that there is no more.
  private func walk(_ client: Client) async throws -> [ChangesAnswer] {
    var pages: [ChangesAnswer] = []
    var since: Int64 = 0
    while true {
      let page = try changePage(try await client.changes(since: since))
      pages.append(page)
      guard page.more else { return pages }
      try #require(page.next > since, "a page that says more is to come got its reader no further")
      since = page.next
    }
  }

  /// `more` says that the page ended at its bound, not that a note is left.
  @Test func aPageOfAll500NotesSaysMoreAndThePageAfterItIsEmpty() async throws {
    try await withServer { s in
      try await placeNotes(s, ofBytes: Array(repeating: 1, count: 500))
      let pages = try await walk(s.client)
      #expect(pages.map(\.notes.count) == [500, 0])
      #expect(pages.last?.next == 500)
    }
  }

  /// A page is bounded in bytes too, and a note that alone has more than a page's bytes is a page of its own. The sizes
  /// leave room for `versions`, which count as well.
  @Test func aPageEndsBeforeTheNoteThatWouldTakeItOverAMebibyteAndHasOneAtLeast() async throws {
    try await withServer { s in
      let half = mebibyte / 2 - 100
      try await placeNotes(s, ofBytes: [half, half, half, 3 * mebibyte, 2 * mebibyte, 1, 1])
      let pages = try await walk(s.client)
      #expect(pages.map(\.notes.count) == [2, 1, 1, 1, 2])
      #expect(pages.map(\.more) == [true, true, true, true, false])
      #expect(pages.flatMap(\.notes).map(\.id) == (0..<7).map(noteID))
    }
  }

  /// What the server holds follows a page's bound and not what the notes come to.
  @Test func aWalkOverNotesFarLargerThanAPageGetsEachOnceAndTheServersMemoryStaysThatOfAPage()
    async throws
  {
    let sizes = Array(repeating: 300 * 1024, count: 300) + [3 * mebibyte]
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await withServer(newDatabase: path) { s in try await placeNotes(s, ofBytes: sizes) }
      try await ServerProgram.run(database: path) { program async throws in
        let notes = try await walk(program.client).flatMap(\.notes)
        #expect(notes.map(\.id) == sizes.indices.map(noteID))
        #expect(notes.map { $0.blob?.count } == sizes)
        #if os(Linux)
          let peak = try program.peakMemory()
          #expect(peak < sizes.reduce(0, +), "\(peak / mebibyte) MiB")
        #endif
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
      let firstEpoch = try await withServer(newDatabase: path) { s in
        try changePage(try await s.client.changes(since: 0)).epoch
      }
      let secondEpoch = try await withServer(database: path) { s in
        try changePage(try await s.client.changes(since: 0)).epoch
      }
      #expect(!firstEpoch.isEmpty)
      #expect(secondEpoch != firstEpoch, "\(firstEpoch) repeated across restarts")
    }
  }
}
