import Foundation
import NotesStore
import ServerTestSupport
import Testing

/// Every put says by an epoch which start of the server its sender looked at. Another database is served only after a
/// start, so a put with another start's epoch may be meant for another database: it is refused and writes nothing. What a
/// note's put answers for each epoch is in note-put-cases.json too.

private let note = "/v1/notes/\(noteA)"
private let keyring = "/v1/keyring"

extension ServerAcceptance {
  @Test func theKeyringsAnswerNamesTheStartsEpochWithAKeyringAndWithNone() async throws {
    try await withServer { s in
      let page = try #require(try await s.client.changes(since: 0).decoded(ChangesAnswer.self))
      let none = try await s.client.keyring()
      #expect(try none.keyring() == nil)
      #expect(try none.epoch() == page.epoch)
      try #require(try await s.client.putKeyring(base: 0, blob: blobOf("k")).status == 200)
      let one = try await s.client.keyring()
      #expect(try one.keyring() != nil)
      #expect(try one.epoch() == page.epoch)
    }
  }

  /// A sender that read the keyring puts with the epoch that this answer gave it, and nothing else.
  @Test func aPutWithTheEpochOfTheKeyringsAnswerIsTaken() async throws {
    try await withServer { s in
      let epoch = try await s.client.keyring().epoch()
      let sender = Client(baseURL: s.client.baseURL, epoch: epoch)
      #expect(try await sender.putKeyring(base: 0, blob: blobOf("k")).status == 200)
      #expect(try await sender.putNote(id: noteA, base: [:], blob: blobOf("x")).status == 200)
    }
  }

  @Test func aPutWithNoEpochOrWithOneThatIsNoneIsRefusedInWordsOfTheEpoch() async throws {
    try await withServer { s in
      let before = try await everyRow(of: s)
      for (path, rest) in [
        (note, #""base":{},"same_as_base":false,"deleted":false,"blob":"eA=="}"#),
        (keyring, #""base_version":0,"blob":"eA=="}"#),
      ] {
        let missing = try await s.client.send("PUT", path, body: Data("{\(rest)".utf8))
        #expect(missing.status == 400, "\(path): \(missing.status) \(missing.text)")
        #expect(missing.refusal == "epoch is required", "\(path): \(missing.text)")
        for epoch in [
          "null", "1", "{}", #""""#, #""E1""#, #""e-1""#, #""e1 ""#,
          #""\#(String(repeating: "e", count: 33))""#,
        ] {
          let answer = try await s.client.send(
            "PUT", path, body: Data(#"{"epoch":\#(epoch),\#(rest)"#.utf8))
          #expect(answer.status == 400, "\(path) \(epoch): \(answer.status) \(answer.text)")
          #expect(
            answer.refusal
              == "epoch must be the one GET /v1/keyring answered, 1 to 32 characters of a-z and 0-9",
            "\(path) \(epoch): \(answer.text)")
        }
      }
      #expect(try await everyRow(of: s) == before, "a refused put wrote")
    }
  }

  /// The puts that this very server would take but for their epoch, sent by one that looked at it before its last start. The
  /// rows hold the change counter, a note's `seq`.
  @Test func putsOfASenderThatLookedBeforeTheLastStartAre412AndWriteNothing() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      let (earlier, saved) = try await withServer(newDatabase: path) { s in
        let epoch = try await s.client.keyring().epoch()
        try #require(try await s.client.putKeyring(base: 0, blob: blobOf("k")).status == 200)
        return (
          epoch, try await s.client.putNote(id: noteA, base: [:], blob: blobOf("x")).versions()
        )
      }
      try await withServer(database: path) { s in
        let now = s.client.epoch
        try #require(now != earlier)
        let sender = Client(baseURL: s.client.baseURL, epoch: earlier)
        let before = try await everyRow(of: s)
        try #require(before.count == 3, "a note, its revision and the keyring: \(before)")
        for (what, answer) in [
          ("an edit", try await sender.putNote(id: noteA, base: saved, blob: blobOf("y"))),
          ("a delete", try await sender.deleteNote(id: noteA, base: saved)),
          ("a new note", try await sender.putNote(id: noteB, base: [:], blob: blobOf("z"))),
          (
            "a put back",
            try await sender.putNote(id: noteA, base: saved, sameAsBase: true, blob: blobOf("x"))
          ),
          ("a password change", try await sender.putKeyring(base: 1, blob: blobOf("changed"))),
        ] {
          #expect(answer.status == 412, "\(what): \(answer.status) \(answer.text)")
          #expect(
            answer.refusal
              == "epoch \(earlier) is another start's, and this one's is \(now): nothing was written. "
              + "GET /v1/keyring again: only where its keyring is still the one this put was made for, send the put again "
              + "with the epoch of that answer",
            "\(what): \(answer.text)")
          #expect(
            answer.headers["content-type"] == "application/json", "\(what): \(answer.headers)")
          #expect(try await everyRow(of: s) == before, "\(what) wrote")
        }

        // With the epoch that the keyring gives by now each is taken
        let again = Client(baseURL: s.client.baseURL, epoch: try await sender.keyring().epoch())
        let back = try await again.putNote(
          id: noteA, base: saved, sameAsBase: true, blob: blobOf("x"))
        #expect(back.status == 200)
        let edited = try await again.putNote(id: noteA, base: saved, blob: blobOf("y"))
        #expect(edited.status == 200)
        #expect(try await again.deleteNote(id: noteA, base: edited.versions()).status == 200)
        #expect(try await again.putNote(id: noteB, base: [:], blob: blobOf("z")).status == 200)
        #expect(try await again.putKeyring(base: 1, blob: blobOf("changed")).status == 200)
      }
    }
  }

  /// Two databases with a keyring of the same version: `base_version` alone would take the put, and the epoch refuses it.
  @Test func aKeyringMeantForAnotherDatabaseLeavesTheOneThatStandsAsItWas() async throws {
    try await withTemporaryFolder { folder in
      let own = folder.appendingPathComponent("own.db").path
      let theirs = folder.appendingPathComponent("theirs.db").path
      let epoch = try await withServer(newDatabase: own) { s in
        try #require(try await s.client.putKeyring(base: 0, blob: blobOf("own")).status == 200)
        return s.client.epoch
      }
      try await withServer(newDatabase: theirs) { s in
        try #require(try await s.client.putKeyring(base: 0, blob: blobOf("theirs")).status == 200)
        let sender = Client(baseURL: s.client.baseURL, epoch: epoch)
        #expect(try await sender.putKeyring(base: 1, blob: blobOf("own, changed")).status == 412)
        #expect(
          try await s.client.keyring().keyring() == KeyringRow(version: 1, blob: blobOf("theirs")))
      }
    }
  }

  /// What the request alone shows is wrong is a 400 whatever its epoch. What only the rows can say, a 409 or a 400, is
  /// never said to one that looked at another start: it would be told of a database it may not have meant. The note's half
  /// of this order is in note-put-cases.json, where each such case names what comes first.
  @Test func ofAKeyringsPutTheRequestsOwnFaultsComeFirstThenTheEpochThenWhatStands() async throws {
    try await withServer { s in
      let sent = "another"
      func answer(_ base: Int64, _ blob: Data?) async throws -> Answer {
        try await s.client.send(
          "PUT", keyring, body: keyringBody(epoch: sent, base: base, blob: blob))
      }
      // With no keyring, where a base above 0 is a 400 of what stands
      #expect(try await answer(-1, blobOf("x")).status == 400)
      #expect(try await answer(0, nil).status == 400)
      #expect(try await answer(0, Data()).status == 400)
      #expect(try await answer(2, blobOf("x")).status == 412)
      #expect(try await answer(0, blobOf("x")).status == 412)
      #expect(try await s.client.keyring().keyring() == nil)

      // With one, where another base is a 409
      try #require(try await s.client.putKeyring(base: 0, blob: blobOf("k")).status == 200)
      #expect(try await answer(-1, blobOf("x")).status == 400)
      #expect(try await answer(1, Data()).status == 400)
      #expect(try await answer(0, blobOf("x")).status == 412)
      #expect(try await answer(5, blobOf("x")).status == 412)
      #expect(try await s.client.keyring().keyring() == KeyringRow(version: 1, blob: blobOf("k")))
    }
  }
}
