import Foundation
import NotesStore
import Testing

private func changePage(_ answer: Answer) throws -> ChangesAnswer {
    try #require(answer.decoded(ChangesAnswer.self), "changes: \(answer.text)")
}

private func object(_ answer: Answer) throws -> [String: Any] {
    try #require(
        try JSONSerialization.jsonObject(with: answer.body) as? [String: Any], "not a JSON object: \(answer.text)")
}

@Test func emptyBlobWithLiveNoteIs400() async throws {
    try await withServer { s in
        let answer = try await s.client.putNote(id: noteA, base: 0, blob: Data())
        #expect(answer.status == 400 && answer.refusal == "blob must not be empty", "\(answer.status) \(answer.text)")
    }
}

@Test func blobDeletedMismatchIs400() async throws {
    try await withServer { s in
        for body in [try noteBody(base: 0, deleted: false, blob: nil), try noteBody(base: 0, deleted: true, blob: blobOf("x"))] {
            let answer = try await s.client.send("PUT", "/v1/notes/\(noteA)", body: body)
            #expect(
                answer.status == 400 && answer.refusal == "blob must be null exactly when deleted is true",
                "\(answer.status) \(answer.text)")
        }
    }
}

@Test func badIDsAre400() async throws {
    try await withServer { s in
        let upper = noteA.uppercased()
        for id in [
            upper, "0B79EC50" + noteA.dropFirst(8), "short", String(noteA.prefix(35)), "not-a-uuid", "xx" + noteA, noteA + "yy",
        ] {
            let body = try noteBody(base: 0, deleted: false, blob: blobOf("x"))
            let answer = try await s.client.send("PUT", "/v1/notes/\(id)", body: body)
            #expect(
                answer.status == 400 && answer.refusal == "id must be a lowercase UUID", "\(id): \(answer.status) \(answer.text)")
        }
    }
}

@Test func changesRequiresSince() async throws {
    try await withServer { s in
        for (path, message) in [
            ("/v1/changes", "since is required"),
            ("/v1/changes?since=-1", "since must be a non-negative integer"),
            ("/v1/changes?since=abc", "since must be a non-negative integer"),
            ("/v1/changes?since=1x", "since must be a non-negative integer"),
            ("/v1/changes?since=", "since must be a non-negative integer"),
        ] {
            let answer = try await s.client.send("GET", path)
            #expect(answer.status == 400 && answer.refusal == message, "\(path): \(answer.status) \(answer.text)")
        }
    }
}

@Test func changesTakesASignedSince() async throws {
    try await withServer { s in
        // The first server read `since` as Go's ParseInt does, a sign allowed.
        let plus = try await s.client.send("GET", "/v1/changes?since=+5")
        #expect(plus.status == 200, "+5: \(plus.status) \(plus.text)")
        let minusZero = try await s.client.send("GET", "/v1/changes?since=-0")
        #expect(minusZero.status == 200, "-0: \(minusZero.status) \(minusZero.text)")
    }
}

@Test func changesPaging() async throws {
    try await withServer { s in
        let c = s.client
        for i in 0..<1200 {
            let id = String(format: "0b79ec50-%04x-4fbd-8654-%012x", i, i)
            #expect(try await c.putNote(id: id, base: 0, blob: blobOf("x")).status == 200, "create \(i)")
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
        for path in ["/v1/changes?since=0", "/v1/changes?since=0&limit=5", "/v1/changes?since=0&limit=abc"] {
            let answer = try changePage(try await c.send("GET", path))
            #expect(answer.notes.count == 500 && answer.more, "\(path): \(answer.notes.count) notes, more \(answer.more)")
        }
    }
}

@Test func partialPageSaysNoMore() async throws {
    try await withServer { s in
        _ = try await s.client.putNote(id: noteA, base: 0, blob: blobOf("x"))
        _ = try await s.client.putNote(id: noteB, base: 0, blob: blobOf("x"))
        #expect(try changePage(try await s.client.changes(since: 0)).more == false)
    }
}

@Test func emptyChangesPageKeepsSince() async throws {
    try await withServer { s in
        _ = try await s.client.putNote(id: noteA, base: 0, blob: blobOf("x"))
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
        _ = try await s.client.putNote(id: noteA, base: 0, blob: blobOf("x"))
        let body = try object(try await s.client.changes(since: 0))
        let notes = try #require(body["notes"] as? [[String: Any]])
        let row = try #require(notes.first)
        #expect(!row.keys.contains("seq"), "\(row.keys.sorted()): next is the cursor")
        #expect(Set(row.keys) == ["id", "version", "deleted", "blob", "updated_at"])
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
    let path = try newDatabasePath()
    let first = try await serve(database: path)
    let firstEpoch = try changePage(try await first.client.changes(since: 0)).epoch
    await first.stop()
    let second = try await serve(database: path)
    let secondEpoch = try changePage(try await second.client.changes(since: 0)).epoch
    await second.stopAndRemoveDatabase()
    #expect(!firstEpoch.isEmpty)
    #expect(secondEpoch != firstEpoch, "\(firstEpoch) repeated across restarts")
}
