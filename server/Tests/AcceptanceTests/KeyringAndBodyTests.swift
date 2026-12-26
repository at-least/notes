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

extension ServerAcceptance {
  /// Never a 404, which is then only a server that does not know the path.
  @Test func keyringMissingIsNull() async throws {
    try await withServer { s in
      let answer = try await s.client.keyring()
      #expect(answer.status == 200, "\(answer.status) \(answer.text)")
      let body = try #require(try JSONSerialization.jsonObject(with: answer.body) as? [String: Any])
      #expect(body["keyring"] is NSNull, "\(answer.text)")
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
      #expect(try await s.client.keyring().keyring()?.version == 1)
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
      #expect(try await s.client.keyring().keyring()?.version == 1)
    }
  }

  @Test func keyringGetReturnsCurrentBlob() async throws {
    try await withServer { s in
      _ = try await s.client.putKeyring(base: 0, blob: blobOf("wrapped"))
      _ = try await s.client.putKeyring(base: 1, blob: blobOf("rotated"))
      #expect(
        try await s.client.keyring().keyring()
          == KeyringRow(version: 2, blob: blobOf("rotated")))
    }
  }

  @Test func keyringRequiresBlob() async throws {
    try await withServer { s in
      for (name, body) in [
        ("no blob", try keyringBody(epoch: s.client.epoch, base: 0, blob: nil)),
        ("an empty blob", try keyringBody(epoch: s.client.epoch, base: 0, blob: Data())),
      ] {
        let answer = try await s.client.send("PUT", "/v1/keyring", body: body)
        #expect(answer.status == 400, "\(name): \(answer.status) \(answer.text)")
        #expect(answer.refusal == "blob is required", "\(name): \(answer.status) \(answer.text)")
      }
    }
  }

  @Test func keyringNegativeBaseVersionIs400() async throws {
    try await withServer { s in
      let answer = try await s.client.putKeyring(base: -1, blob: blobOf("x"))
      #expect(answer.status == 400, "\(answer.status) \(answer.text)")
      #expect(answer.refusal == "base_version must be >= 0", "\(answer.status) \(answer.text)")
    }
  }

  @Test func keyringPutWithoutItsBaseVersionIsNoSetup() async throws {
    try await withServer { s in
      let answer = try await s.client.send(
        "PUT", "/v1/keyring", body: Data(#"{"epoch":"\#(s.client.epoch)","blob":"eA=="}"#.utf8))
      #expect(answer.status == 400, "\(answer.status) \(answer.text)")
      #expect(answer.refusal == "base_version is required", "\(answer.status) \(answer.text)")
      #expect(try await s.client.keyring().keyring() == nil)
    }
  }

  @Test func updatedAtStampsEachWrite() async throws {
    let stamps = Stamps(from: 1_700_000_000_000)
    let now: @Sendable () -> Int64 = { stamps.stamp() }
    try await withServer(now: now) { s in
      let c = s.client
      let v1 = try await c.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
      #expect(try await updatedAt(c) == 1_700_000_000_001, "the first write")
      _ = try await c.putNote(id: noteA, base: v1, blob: blobOf("v2"))
      #expect(try await updatedAt(c) == 1_700_000_000_002, "the second write")
    }
  }

  @Test func updatedAtIsTheWallClock() async throws {
    try await withServer { s in
      let before = wallClock()
      _ = try await s.client.putNote(id: noteA, base: [:], blob: blobOf("v1"))
      let after = wallClock()
      let stamped = try await updatedAt(s.client)
      #expect((before...after).contains(stamped), "\(stamped), put from \(before) to \(after)")
    }
  }

  @Test func changesOrderedBySeq() async throws {
    try await withServer { s in
      let c = s.client
      let v1 = try await c.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
      _ = try await c.putNote(id: noteB, base: [:], blob: blobOf("v1"))
      // The update moves noteA past noteB: seq order and insert order differ.
      #expect(try await c.putNote(id: noteA, base: v1, blob: blobOf("v2")).status == 200, "update")
      let page = try changePage(try await c.changes(since: 0))
      #expect(page.notes.map(\.id) == [noteB, noteA])
      #expect(page.next == 3)
    }
  }

  /// The words say each cause, as the server cannot tell which it was: a number that does not fit is no mistake of syntax.
  @Test func aBodyThatIsNotTheJSONWantedIsRefusedInWordsThatNameEachCause() async throws {
    try await withServer { s in
      let note = "/v1/notes/\(noteA)"
      let keyring = "/v1/keyring"
      for (path, body) in [
        (note, "{oops"), (keyring, "{oops"), (note, "null"), (keyring, "null"), (note, "[]"),
        (
          note, #"{"epoch":"e1","base":{"e1":3.5},"same_as_base":false,"deleted":true,"blob":null}"#
        ),
        (
          note,
          #"{"epoch":"e1","base":{"e1":9223372036854775808},"same_as_base":false,"deleted":true,"blob":null}"#
        ),
        (keyring, #"{"epoch":"e1","base_version":1.5,"blob":"eA=="}"#),
      ] {
        let answer = try await s.client.send("PUT", path, body: Data(body.utf8))
        #expect(answer.status == 400, "\(path) \(body): \(answer.status) \(answer.text)")
        #expect(
          answer.refusal
            == "bad JSON body: it must be a JSON object, and each number in it an integer that 64 bits hold",
          "\(path) \(body): \(answer.text)")
      }
    }
  }

  /// Every text the contract has in a body is ASCII, and any other could cost the server minutes to compare. A decoder takes
  /// a body with zero bytes for UTF-16, in which each byte of a combining mark may be below 0x80.
  @Test func aBodyThatIsNotASCIIOrHasAnEscapeOfACharacterIsRefusedWithThePlace() async throws {
    let whole = #""base":{},"same_as_base":false,"deleted":true,"blob":null}"#
    let wanted =
      #"the body must be ASCII, each byte from 0x01 to 0x7F, with no character written as a \u escape"#
    let bodies: [(what: String, body: Data, found: String)] = [
      ("an accent in a name", Data(#"{"é":1,\#(whole)"#.utf8), "the byte at offset 2 is 0xC3"),
      ("a mark in a name", Data("{\"\u{301}\":1,\(whole)".utf8), "the byte at offset 2 is 0xCC"),
      (
        "an escaped mark in a name", Data(#"{"\u0301":1,\#(whole)"#.utf8),
        #"a \u escape is at offset 2"#
      ),
      (
        "an escaped letter", Data(#"{"b\u0061se":1,\#(whole)"#.utf8), #"a \u escape is at offset 3"#
      ),
      (
        "an escape after an escaped backslash", Data(#"{"\\\u0301":1,\#(whole)"#.utf8),
        #"a \u escape is at offset 4"#
      ),
      (
        "UTF-16, low byte first",
        try #require("{\"\u{301}\":1,\(whole)".data(using: .utf16LittleEndian)),
        "the byte at offset 1 is 0x00"
      ),
      (
        "UTF-16, high byte first",
        try #require("{\"\u{301}\":1,\(whole)".data(using: .utf16BigEndian)),
        "the byte at offset 0 is 0x00"
      ),
      ("the byte past ASCII", Data(#"{\#(whole)"#.utf8) + [0x80], "the byte at offset 59 is 0x80"),
    ]
    try await withServer { s in
      for path in ["/v1/notes/\(noteA)", "/v1/keyring"] {
        for (what, body, found) in bodies {
          let answer = try await s.client.send("PUT", path, body: body)
          #expect(answer.status == 400, "\(what), \(path): \(answer.status) \(answer.text)")
          #expect(answer.refusal == "\(wanted), and \(found)", "\(what), \(path): \(answer.text)")
        }
      }
      #expect(try changePage(try await s.client.changes(since: 0)).notes.isEmpty)
    }
  }

  /// The app's JSONEncoder writes a slash of base64 as `\/`. A backslash that is written `\\` escapes no letter after it.
  @Test func aBodyWithTheEscapesThatStandForASCIIIsTaken() async throws {
    try await withServer { s in
      let blob = Data([0xFF, 0xFF, 0xFF])
      for (id, name) in [(noteA, #"a\/b\n\"\t"#), (noteB, #"\\u0301"#), (noteID(1), "\u{7F}")] {
        let answer = try await s.client.send(
          "PUT", "/v1/notes/\(id)",
          body: Data(
            #"{"\#(name)":1,"epoch":"\#(s.client.epoch)","base":{},"same_as_base":false,"deleted":false,"blob":"\/\/\/\/"}"#
              .utf8))
        #expect(answer.status == 200, "\(name): \(answer.status) \(answer.text)")
      }
      let page = try changePage(try await s.client.changes(since: 0))
      #expect(page.notes.map(\.blob) == [blob, blob, blob])
    }
  }

  @Test func jsonContentType() async throws {
    try await withServer { s in
      for (path, status) in [
        ("/v1/changes?since=0", 200), ("/v1/keyring", 200), ("/v1/changes", 400),
      ] {
        let answer = try await s.client.send("GET", path)
        #expect(answer.status == status, "\(path): \(answer.status)")
        #expect(answer.headers["content-type"] == "application/json", "\(path): \(answer.headers)")
      }
    }
  }

  @Test func oneByteBlobRoundTrips() async throws {
    try await withServer { s in
      let created = try await s.client.putNote(id: noteA, base: [:], blob: blobOf("x"))
      #expect(created.status == 200, "create")
      let changes = try await s.client.changes(since: 0)
      #expect(try changePage(changes).notes.first?.blob == blobOf("x"))
    }
  }

  @Test func aHeadIsAnsweredAsTheGetBesideItWithoutTheBody() async throws {
    try await withServer { s in
      for (path, status) in [
        ("/healthz", 200), ("/v1/keyring", 200), ("/v1/changes?since=0", 200), ("/v1/changes", 400),
        ("/v1/nothing", 404),
      ] {
        let get = try await s.client.sendRaw("GET", path)
        let head = try await s.client.sendRaw("HEAD", path)
        #expect(get.status == status, "GET \(path)")
        #expect(!get.body.isEmpty, "GET \(path)")
        #expect(head.status == status, "HEAD \(path)")
        #expect(head.body.isEmpty, "HEAD \(path): \(head.text)")
        #expect(head.headers["content-type"] == get.headers["content-type"], "\(head.headers)")
        // A refusal of the path names the method, which is one letter longer
        let longer = status == 404 ? 1 : 0
        #expect(
          head.headers["content-length"] == "\(get.body.count + longer)", "\(path): \(head.headers)"
        )
      }
    }
  }

  @Test func aNoteWithNoNumberLeftIsRefusedInWordsOfItsNextSave() async throws {
    try await withServer { s in
      try await placeNote(
        s, id: noteA, saveNumber: Int64.max, versions: ["e1": 3], deleted: false, blob: blobOf("x"))
      let answer = try await s.client.putNote(id: noteA, base: ["e1": 3], blob: blobOf("y"))
      #expect(answer.status == 400, "\(answer.text)")
      #expect(answer.refusal == "no number is left for the note's next save", "\(answer.text)")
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
          method, path,
          body: noteBody(epoch: s.client.epoch, base: [:], deleted: false, blob: blobOf("x")))
        #expect(answer.status == 405, "\(method) \(path)")
        #expect(
          answer.headers["allow"] == allow,
          "\(method) \(path): Allow \(answer.headers["allow"] ?? "none")")
        #expect(
          answer.refusal == "\(method) \(path) was asked for, and this path takes \(allow)",
          "\(answer.text)")
        #expect(answer.headers["content-type"] == "application/json", "\(answer.headers)")
      }
      for path in [
        "/v1/nope", "/v1/notes/", "/v1/notes/\(noteA)/more", "/v1/changes/", "/v2/changes",
        "/v2/keyring",
      ] {
        let answer = try await s.client.send("GET", path)
        #expect(answer.status == 404, "\(path)")
        #expect(
          answer.refusal == "GET \(path) was asked for, and this server has no such path",
          "\(answer.text)")
        #expect(answer.headers["content-type"] == "application/json", "\(answer.headers)")
      }
    }
  }

  /// A missing field is never read as its zero, which would make a create or an edit of what is neither. The refusal
  /// names the field.
  @Test func eachFieldOfANotesPutIsRequired() async throws {
    try await withServer { s in
      let whole: [String: Any] = [
        "epoch": s.client.epoch, "base": Versions(), "same_as_base": false, "deleted": true,
        "blob": NSNull(),
      ]
      for field in whole.keys.sorted() {
        let body = try JSONSerialization.data(withJSONObject: whole.filter { $0.key != field })
        let answer = try await s.client.send("PUT", "/v1/notes/\(noteA)", body: body)
        #expect(answer.status == 400, "without \(field): \(answer.status) \(answer.text)")
        #expect(answer.refusal == "\(field) is required", "without \(field): \(answer.text)")
      }
      #expect(try changePage(try await s.client.changes(since: 0)).notes.isEmpty)
    }
  }

  @Test func aFieldOfAnotherTypeIsRefusedWithWhatItMustBe() async throws {
    try await withServer { s in
      let note = "/v1/notes/\(noteA)"
      for (path, body, words) in [
        (
          note, #"{"epoch":"e1","base":{},"same_as_base":null,"deleted":true,"blob":null}"#,
          "same_as_base must be true or false"
        ),
        (
          note, #"{"epoch":"e1","base":{},"same_as_base":false,"deleted":1,"blob":null}"#,
          "deleted must be true or false"
        ),
        (
          note, #"{"epoch":"e1","base":{},"same_as_base":false,"deleted":false,"blob":"%"}"#,
          "blob must be standard base64, or null for a deleted note"
        ),
        (
          note, #"{"epoch":"e1","base":{},"same_as_base":false,"deleted":false,"blob":7}"#,
          "blob must be standard base64, or null for a deleted note"
        ),
        (
          "/v1/keyring", #"{"epoch":"e1","base_version":"1","blob":"eA=="}"#,
          "base_version must be an integer >= 0"
        ),
        (
          "/v1/keyring", #"{"epoch":"e1","base_version":0,"blob":"%"}"#,
          "blob must be standard base64 and not empty"
        ),
        (
          "/v1/keyring", #"{"epoch":"e1","base_version":0,"blob":7}"#,
          "blob must be standard base64 and not empty"
        ),
      ] {
        let answer = try await s.client.send("PUT", path, body: Data(body.utf8))
        #expect(answer.status == 400, "\(body): \(answer.status)")
        #expect(answer.refusal == words, "\(body): \(answer.text)")
      }
    }
  }

  @Test func aBaseThatIsNoVersionIsRefusedInItsOwnWords() async throws {
    try await withServer { s in
      for base in [
        #"{"":1}"#, #"{"E1":1}"#, #"{"\#(String(repeating: "e", count: 33))":1}"#, #"{"e1":0}"#,
        "[]",
        "4", "null",
      ] {
        let answer = try await s.client.send(
          "PUT", "/v1/notes/\(noteA)",
          body: Data(
            #"{"epoch":"e1","base":\#(base),"same_as_base":false,"deleted":true,"blob":null}"#.utf8)
        )
        #expect(
          answer.refusal
            == "base must be an object of epochs, each 1 to 32 characters of a-z and 0-9, and numbers from 1, "
            + "or {} for a note never uploaded",
          "base \(base): \(answer.status) \(answer.text)")
      }
    }
  }

  @Test func healthz() async throws {
    try await withServer { s in
      let answer = try await s.client.send("GET", "/healthz")
      #expect(answer.status == 200)
      #expect(answer.text == "ok\n")
    }
  }
}
