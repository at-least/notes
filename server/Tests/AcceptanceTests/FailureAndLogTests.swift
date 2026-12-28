import Foundation
import NotesHTTP
import NotesStore
import ServerTestSupport
import Testing

private func changePage(_ answer: Answer) throws -> ChangesAnswer {
  try #require(answer.decoded(ChangesAnswer.self), "changes: \(answer.text)")
}

private func updatedAt(_ c: Client) async throws -> Int64 {
  try #require(
    changePage(try await c.changes(since: 0)).notes.first?.updatedAt, "no row in changes")
}

extension ServerAcceptance {
  @Test func concurrentPutsAllSucceedAndAllComeBack() async throws {
    try await withServer { s in
      let puts = 16
      let ids = (0..<puts).map(noteID)
      try await withThrowingTaskGroup(of: Void.self) { group in
        for id in ids {
          group.addTask {
            let answer = try await s.client.putNote(id: id, base: [:], blob: blobOf("x"))
            #expect(try Array(answer.versions().values) == [1], "\(id): \(answer.text)")
          }
        }
        try await group.waitForAll()
      }
      let notes = try changePage(try await s.client.changes(since: 0)).notes
      #expect(notes.count == puts)
      #expect(Set(notes.map(\.id)) == Set(ids))
    }
  }

  /// Two writes wait for the writer that another connection holds, and the clients of both are gone before the hold ends. The
  /// one that is first at the server's own writer waits for the lock, and the other waits behind it. Neither has begun, so
  /// OneSQLite would drop either whose caller is cancelled. Both are made as Hummingbird cancels no request whose client went
  /// away. Which is which nothing here says, so neither is counted on.
  @Test func aWriteIsNotCancelledByItsRequest() async throws {
    let puts = PutsReached()
    try await withOneEventLoop { loop in
      try await withServer(now: puts.clock, on: loop) { s in
        try await withTheWriterHeld(of: s) { endTheHold in
          let body = try noteBody(
            epoch: s.client.epoch, base: [:], deleted: false, blob: blobOf("x"))
          // On connections of the test's own, which are closed at once: URLSession, cancelled, may not have sent anything
          for id in [noteA, noteB] {
            let connection = try RawConnection(
              host: "127.0.0.1", port: try #require(s.client.baseURL.port))
            defer { connection.end() }
            let head =
              "PUT /v1/notes/\(id) HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(body.count)\r\n\r\n"
            try await connection.send(Data(head.utf8) + body)
            try await puts.wait(for: 1)
          }
          // Their closes as well
          try await waitUntilTheServerHasReadWhatWasSent(s)
          endTheHold()
        }
        try await waitUntilTheServerHolds([noteA, noteB], s)
      }
    }
  }

  /// Returns once the server holds the notes `ids`, in whatever order they came. Where the test is cancelled first, as at
  /// its time limit, it records what the server holds: what is thrown by then is shown nowhere.
  private func waitUntilTheServerHolds(_ ids: Set<String>, _ served: Served) async throws {
    var held: [String] = []
    do {
      while true {
        held = try changePage(try await served.client.changes(since: 0)).notes.map(\.id)
        if Set(held) == ids { return }
        try await Task.sleep(for: .milliseconds(10))
      }
    } catch {
      if Task.isCancelled {
        Issue.record("the server was to hold the notes \(ids.sorted()), and holds \(held)")
      }
      throw error
    }
  }

  @Test func aRefusedCommitDoesNotRefuseTheNextWrite() async throws {
    try await withServer { s in
      // The trigger breaks a deferred foreign key at the commit, so the commit is refused and the write rolled back.
      try await refuseCommitsOfRevisions(s)
      let refused = try await s.client.putNote(id: noteA, base: [:], blob: blobOf("x"))
      #expect(refused.status == 500, "\(refused.status) \(refused.text)")
      #expect(refused.refusal == "write note", "\(refused.status) \(refused.text)")
      #expect(!refused.holds(key: "versions"), "\(refused.status) \(refused.text)")
      let keyring = try await s.client.putKeyring(base: 0, blob: blobOf("k"))
      #expect(keyring.status == 200, "the keyring's put right after: \(keyring.status)")
      #expect(keyring.text == "{}\n", "the keyring's put right after: \(keyring.status)")
      #expect(
        try changePage(try await s.client.changes(since: 0)).notes.isEmpty,
        "the refused row is not stored")
    }
  }

  @Test func storeFailuresAnswer500() async throws {
    try await withServer { s in
      try await whileTheStoreIsBroken(s) {
        for (operation, method, path, body, message) in [
          ("changes", "GET", "/v1/changes?since=0", nil, "read changes"),
          (
            "put note", "PUT", "/v1/notes/\(noteA)",
            try noteBody(epoch: s.client.epoch, base: [:], deleted: false, blob: blobOf("x")),
            "write note"
          ),
          ("get keyring", "GET", "/v1/keyring", nil, "read keyring"),
          (
            "put keyring", "PUT", "/v1/keyring",
            try keyringBody(epoch: s.client.epoch, base: 0, blob: blobOf("x")),
            "write keyring"
          ),
        ] {
          let answer = try await s.client.send(method, path, body: body)
          #expect(
            answer.status == 500, "\(operation) on a failed store: \(answer.status) \(answer.text)")
          #expect(
            answer.refusal == message,
            "\(operation) on a failed store: \(answer.status) \(answer.text)"
          )
          #expect(
            !answer.holds(key: "versions"),
            "\(operation) on a failed store: \(answer.status) \(answer.text)")
        }
      }
    }
  }

  @Test func storeFailureIsLoggedWithItsCause() async throws {
    try await withServer { s in
      try await whileTheStoreIsBroken(s) {
        for (operation, method, path, body) in [
          ("read changes", "GET", "/v1/changes?since=0", nil),
          (
            "write note", "PUT", "/v1/notes/\(noteA)",
            try noteBody(epoch: s.client.epoch, base: [:], deleted: false, blob: blobOf("x"))
          ),
          (
            "write note", "PUT", "/v1/notes/\(noteA)",
            try noteBody(epoch: s.client.epoch, base: [:], deleted: true, blob: nil)
          ),
          ("read keyring", "GET", "/v1/keyring", nil),
          (
            "write keyring", "PUT", "/v1/keyring",
            try keyringBody(epoch: s.client.epoch, base: 0, blob: blobOf("x"))
          ),
        ] {
          _ = s.takeLoggedLines()
          _ = try await s.client.send(method, path, body: body)
          // The store's line comes first; the request's own line follows it.
          let lines = s.takeLoggedLines()
          let cause = try #require(lines.first, "\(method) \(path) logged no cause")
          let requestLine = try #require(
            lines.count == 2 ? lines.last : nil, "\(method) \(path) logged \(lines)")
          #expect(requestLine.hasPrefix(method + " "), "\(method) \(path) logged \(lines)")
          #expect(cause.hasPrefix(operation + ": "), "logged \(cause)")
          #expect(cause.count > operation.count + 2, "logged \(cause)")
        }
      }
    }
  }

  /// One such row makes every page it is on a 500, so the log says which row it is. The database refuses a value of another
  /// type than its column's, so what is left are texts of another form.
  @Test(arguments: ["'secret'", #"'{"E1":1}'"#, #"'{"e1":0}'"#, "CAST(x'7B22FF223A317D' AS TEXT)"])
  func aRowWhoseVersionsCannotBeReadIsNamedInTheLogByItsNoteAndTheColumn(versions: String)
    async throws
  {
    try await withServer { s in
      for id in [noteA, noteB] {
        #expect(try await s.client.putNote(id: id, base: [:], blob: blobOf("x")).status == 200)
      }
      try await statements(s, ["UPDATE notes SET versions = \(versions) WHERE id = '\(noteB)'"])
      for (operation, method, path, body) in [
        ("read changes", "GET", "/v1/changes?since=0", nil),
        (
          "write note", "PUT", "/v1/notes/\(noteB)",
          try noteBody(epoch: s.client.epoch, base: [:], deleted: false, blob: blobOf("y"))
        ),
      ] {
        _ = s.takeLoggedLines()
        let answer = try await s.client.send(method, path, body: body)
        #expect(answer.status == 500, "\(answer.text)")
        #expect(answer.refusal == operation, "\(answer.text)")
        let lines = s.takeLoggedLines()
        #expect(lines.count == 2, "\(lines)")
        #expect(
          lines.first?.hasPrefix(
            "\(operation): the row of the note \(noteB) cannot be read, for its column versions: ")
            == true,
          "\(lines)")
        #expect(!lines.joined().contains("secret"), "\(lines)")
      }
    }
  }

  @Test func aRowWhoseIdIsNoUTF8IsNamedInTheLogByTheIdsBytes() async throws {
    try await withServer { s in
      #expect(try await s.client.putNote(id: noteA, base: [:], blob: blobOf("x")).status == 200)
      try await statements(s, ["UPDATE notes SET id = CAST(x'61FF' AS TEXT)"])
      _ = s.takeLoggedLines()
      #expect(try await s.client.changes(since: 0).status == 500)
      let lines = s.takeLoggedLines()
      #expect(
        lines.first
          == "read changes: the row of the note whose id has the bytes 61ff cannot be read, for its column id: it is no UTF-8",
        "\(lines)")
    }
  }

  @Test func eachRequestLeavesOneLogLine() async throws {
    try await withServer { s in
      let blob = "c2VjcmV0"
      let caddy = "203.0.113.7"
      let epoch = s.client.epoch
      // The start's own lines
      _ = s.takeLoggedLines()
      for (forwardedFor, method, path, body, want) in [
        (
          "\(caddy)", "PUT", "/v1/notes/\(noteA)",
          #"{"epoch":"\#(epoch)","base":{},"same_as_base":false,"deleted":false,"blob":"\#(blob)"}"#,
          #"^PUT /v1/notes/\#(noteA) 200 \d+ms from 203\.0\.113\.7$"#
        ),
        (
          "\(caddy)", "PUT", "/v1/notes/\(noteA)",
          #"{"epoch":"\#(epoch)","base":{"e1":7},"same_as_base":false,"deleted":false,"blob":"\#(blob)"}"#,
          #"^PUT /v1/notes/\#(noteA) 409 \d+ms from 203\.0\.113\.7: base is behind the row in [0-9a-f]{32} \(none, the row 1\)$"#
        ),
        (
          "\(caddy)", "PUT", "/v1/notes/\(noteA)",
          #"{"epoch":"\#(epoch)","base":{},"same_as_base":true,"deleted":false,"blob":"\#(blob)"}"#,
          #"^PUT /v1/notes/\#(noteA) 400 \d+ms from 203\.0\.113\.7: same_as_base must be false when base is \{\} or deleted is true$"#
        ),
        (
          "\(caddy)", "PUT", "/v1/keyring",
          #"{"epoch":"\#(epoch)","base_version":0,"blob":"\#(blob)"}"#,
          #"^PUT /v1/keyring 200 \d+ms from 203\.0\.113\.7$"#
        ),
        (
          "\(caddy)", "PUT", "/v1/keyring",
          #"{"epoch":"\#(epoch)","base_version":3,"blob":"\#(blob)"}"#,
          #"^PUT /v1/keyring 409 \d+ms from 203\.0\.113\.7: base_version 3, stored 1$"#
        ),
        (
          "\(caddy)", "PUT", "/v1/keyring",
          #"{"epoch":"another","base_version":1,"blob":"\#(blob)"}"#,
          #"^PUT /v1/keyring 412 \d+ms from 203\.0\.113\.7: epoch another is another start's, and this one's is \#(epoch): nothing was written\."#
        ),
        (
          "\(caddy)", "GET", "/v1/changes?since=1%0A2", "",
          #"^GET /v1/changes 400 \d+ms from 203\.0\.113\.7: since must be from 0 to 9223372036854775807, in the digits 0-9 alone, and 1%0A2 was sent$"#
        ),
        (
          "\(caddy)", "GET", "/v1/nothing", "",
          #"^GET /v1/nothing 404 \d+ms from 203\.0\.113\.7: no such path$"#
        ),
        (
          "\(caddy)", "POST", "/v1/keyring", "",
          #"^POST /v1/keyring 405 \d+ms from 203\.0\.113\.7: takes GET, PUT$"#
        ),
        (
          "\(caddy)", "HEAD", "/v1/nothing", "",
          #"^HEAD /v1/nothing 404 \d+ms from 203\.0\.113\.7: no such path$"#
        ),
        (
          "\(caddy)", "HEAD", "/v1/keyring", "",
          #"^HEAD /v1/keyring 200 \d+ms from 203\.0\.113\.7$"#
        ),
        ("", "GET", "/healthz", "", #"^GET /healthz 200 \d+ms from 127\.0\.0\.1:\d+$"#),
      ] {
        let answer = try await s.client.send(
          method, path, body: body.isEmpty ? nil : Data(body.utf8),
          from: forwardedFor.isEmpty ? nil : forwardedFor)
        _ = answer
        let lines = s.takeLoggedLines()
        let line = try #require(
          lines.count == 1 ? lines.first : nil, "\(method) \(path) logged \(lines)")
        #expect(
          line.range(of: want, options: .regularExpression) != nil, "logged \(line), want \(want)")
        #expect(!line.contains(blob), "logged \(line): no blob")
      }
    }
  }

  /// A path may be as long as the parser takes a target, some 80 KiB, and is written neither into the answer nor into the
  /// log at that length.
  @Test func aLongPathIsNamedByItsStartInTheAnswerAndInTheLogLine() async throws {
    try await withServer { s in
      let start = "/v1/" + String(repeating: "a", count: 56)
      _ = s.takeLoggedLines()
      for (path, named) in [
        (start, start), (start + "a", "\(start)… (61 characters)"),
        (start + String(repeating: "a", count: 70_000), "\(start)… (70060 characters)"),
      ] {
        let answer = try await s.client.sendRaw("GET", path)
        #expect(answer.status == 404)
        #expect(answer.refusal == "GET \(named) was asked for, and this server has no such path")
        let lines = s.takeLoggedLines()
        #expect(lines.count == 1, "\(lines)")
        #expect(lines.first?.hasPrefix("GET \(named) 404 ") == true, "\(lines)")
      }
    }
  }

  /// The framework answers a head that its HTTP parser refuses, and the server never sees it. The log rests on that: a path and a
  /// `since` are written there as they were sent, and no target that is taken holds a line break or an escape. A head of the
  /// very size and the very number of headers that are taken gets the server's own answer.
  @Test
  func aHeadHTTPCannotParseGetsA400OfNoBodyAndLeavesNoLogLineAndTheLargestOneTheServersAnswer()
    async throws
  {
    try await withServer { s in
      _ = s.takeLoggedLines()
      let end = Data(" HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
      // The target and the headers' names and values may come to 80 KiB together: the bytes left for a request's own beside
      // the two headers of `end`
      let leftBesideEnd =
        80 * 1024 - "Host".count - "localhost".count - "Connection".count - "close".count
      var requests = [
        ("no HTTP", Data("no HTTP\r\n\r\n".utf8)),
        (
          "a target one byte too long",
          Data("GET /\(String(repeating: "a", count: leftBesideEnd))".utf8) + end
        ),
        (
          "a header one byte too long",
          Data("GET / HTTP/1.1\r\nX: \(String(repeating: "a", count: leftBesideEnd - 1))".utf8)
            + end.dropFirst(9)
        ),
        (
          "1,001 headers",
          Data("GET / HTTP/1.1\(String(repeating: "\r\na: b", count: 999))".utf8) + end.dropFirst(9)
        ),
      ]
      for byte: UInt8 in [0x01, 0x09, 0x0A, 0x0D, 0x1B, 0x7F, 0x80, 0xC2, 0xFF] {
        requests.append(
          ("the byte \(byte) in a path", Data("GET /v1/a".utf8) + [byte, 0x61] + end))
        requests.append(
          (
            "the byte \(byte) in a since",
            Data("GET /v1/changes?since=1".utf8) + [byte, 0x61] + end
          ))
      }
      for (what, request) in requests {
        let answer = try await s.client.sendRaw(request)
        #expect(answer.status == 400, "\(what): \(answer.status) \(answer.text)")
        #expect(answer.body.isEmpty, "\(what): \(answer.text)")
        #expect(s.takeLoggedLines().isEmpty, "\(what)")
      }
      for (what, request) in [
        (
          "the longest target",
          Data("GET /\(String(repeating: "a", count: leftBesideEnd - 1))".utf8) + end
        ),
        (
          "the longest header",
          Data("GET / HTTP/1.1\r\nX: \(String(repeating: "a", count: leftBesideEnd - 2))".utf8)
            + end.dropFirst(9)
        ),
        (
          "1,000 headers",
          Data("GET / HTTP/1.1\(String(repeating: "\r\na: b", count: 998))".utf8) + end.dropFirst(9)
        ),
      ] {
        let answer = try await s.client.sendRaw(request)
        #expect(answer.status == 404, "\(what): \(answer.status) \(answer.text)")
        #expect(answer.refusal?.hasSuffix("this server has no such path") == true, "\(what)")
        #expect(s.takeLoggedLines().count == 1, "\(what)")
      }
    }
  }

  /// The head is handed on before the body is read, so this one is the server's to answer.
  @Test func aBodyHTTPCannotParseIsRefusedByTheServerInOneLogLine() async throws {
    try await withServer { s in
      _ = s.takeLoggedLines()
      let head =
        "PUT /v1/notes/\(noteA) HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n"
      let answer = try await s.client.sendRaw(Data((head + "zz\r\n").utf8))
      #expect(answer.status == 400, "\(answer.text)")
      #expect(answer.refusal == "the body could not be read to its end", "\(answer.text)")
      let lines = s.takeLoggedLines()
      #expect(lines.count == 1, "\(lines)")
      #expect(lines.first?.hasPrefix("PUT /v1/notes/\(noteA) 400 ") == true, "\(lines)")
      #expect(
        lines.first?.hasSuffix(": the body could not be read to its end") == true, "\(lines)")
    }
  }

  /// Of the refused put's base the line holds the numbers of the epochs in which it is behind the row, and none of the rest
  /// of its text.
  @Test func aConflictsLogLineSaysTheEpochsOfTheRowTheBaseIsBehindInAndNoOther() async throws {
    try await withServer { s in
      try await placeNote(
        s, id: noteA, saveNumber: 5, versions: ["e1": 3, "e2": 5, "e3": 2], deleted: false,
        blob: blobOf("x"))
      _ = s.takeLoggedLines()
      let answer = try await s.client.putNote(
        id: noteA, base: ["e1": 2, "e3": 9, "sentalone": 4], blob: blobOf("y"))
      #expect(answer.status == 409, "\(answer.text)")
      let lines = s.takeLoggedLines()
      let line = try #require(lines.count == 1 ? lines.first : nil, "logged \(lines)")
      #expect(
        line.hasSuffix(": base is behind the row in e1 (2, the row 3), e2 (none, the row 5)"),
        "logged \(line)")
    }
  }

  /// A row holds as many epochs as its saves have had, so the line has a bound of its own.
  @Test func aConflictsLogLineNamesFourEpochsAndSaysHowManyMoreThereAre() async throws {
    try await withServer { s in
      try await placeNote(
        s, id: noteA, saveNumber: 9,
        versions: ["e1": 1, "e2": 2, "e3": 3, "e4": 4, "e5": 5, "e6": 6],
        deleted: false, blob: blobOf("x"))
      let four =
        "e1 (none, the row 1), e2 (1, the row 2), e3 (none, the row 3), e4 (none, the row 4)"
      let refused: [(base: [String: Int64], reason: String)] = [
        (["e2": 1], "\(four) and 2 more"),
        (["e2": 1, "e5": 5, "e6": 6], four),
      ]
      for (base, reason) in refused {
        _ = s.takeLoggedLines()
        let answer = try await s.client.putNote(id: noteA, base: base, blob: blobOf("y"))
        #expect(answer.status == 409, "\(answer.text)")
        let lines = s.takeLoggedLines()
        let line = try #require(lines.count == 1 ? lines.first : nil, "logged \(lines)")
        #expect(line.hasSuffix(": base is behind the row in \(reason)"), "logged \(line)")
      }
    }
  }

  @Test func refusalsAreNotHTMLEscaped() async throws {
    try await withServer { s in
      let answer = try await s.client.send(
        "PUT", "/v1/keyring", body: keyringBody(epoch: s.client.epoch, base: -1, blob: blobOf("x")))
      #expect(answer.text == #"{"error":"base_version must be >= 0"}"# + "\n")
    }
  }

  @Test func serveStampsMillisecondsAndAFreshEpochPerStart() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      let epoch1 = try await withServer(newDatabase: path) { s in
        let before = wallClock()
        #expect(
          try await s.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).status == 200,
          "create"
        )
        let stamped = try await updatedAt(s.client)
        #expect((before...wallClock()).contains(stamped), "\(stamped), put after \(before)")
        let epoch = try changePage(try await s.client.changes(since: 0)).epoch
        #expect(epoch.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil, "\(epoch)")
        return epoch
      }
      let epoch2 = try await withServer(database: path) { s in
        try changePage(try await s.client.changes(since: 0)).epoch
      }
      #expect(epoch2 != epoch1, "a second start over the same database answered the first's epoch")
    }
  }

  @Test func twoServersOnOneDatabaseAnswerEveryWrite() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await withServer(newDatabase: path) { first in
        try await withServer(database: path) { second in
          let servers = [first, second]
          let ids = (0..<32).map(noteID)
          try await withThrowingTaskGroup(of: Void.self) { group in
            for (i, id) in ids.enumerated() {
              group.addTask {
                let answer = try await servers[i % 2].client.putNote(
                  id: id, base: [:], blob: blobOf("x"))
                #expect(
                  try Array(answer.versions().values) == [1],
                  "create \(id) on server \(i % 2): \(answer.text)")
              }
            }
            try await group.waitForAll()
          }
          let notes = try changePage(try await servers[0].client.changes(since: 0)).notes
          #expect(notes.count == 32, "changes after both servers' writes")
        }
      }
    }
  }

  /// That a note's saves in one epoch are one chain rests on it. Another connection holds the writer until all the puts
  /// have reached the servers, so a server that looked at the row before its write began would find none for every one of
  /// them. Each client has fewer than the six connections URLSession opens to one server, so that none waits for another's
  /// answer.
  @Test func ofPutsOfOneNoteFromOneBaseSentSideBySideOneLands() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      let puts = PutsReached()
      try await withServer(newDatabase: path, now: puts.clock) { first in
        try await withServer(database: path, now: puts.clock) { second in
          let texts = (0..<8).map { blobOf("text \($0)") }
          var answers: [(text: Data, answer: Answer)] = []
          try await withTheWriterHeld(of: first) { endTheHold in
            answers = try await withThrowingTaskGroup(of: (text: Data, answer: Answer).self) {
              group in
              for (i, text) in texts.enumerated() {
                let client = (i % 2 == 0 ? first : second).client
                group.addTask {
                  (text, try await client.putNote(id: noteA, base: [:], blob: text))
                }
              }
              try await puts.wait(for: texts.count)
              endTheHold()
              return try await group.reduce(into: []) { $0.append($1) }
            }
          }
          #expect(answers.count == texts.count)
          let landed = answers.filter { $0.answer.status == 200 }
          try #require(
            landed.count == 1, "\(answers.map { "\($0.answer.status) \($0.answer.text)" })")
          let versions = try landed[0].answer.versions()
          for (text, answer) in answers where text != landed[0].text {
            #expect(answer.status == 409, "\(answer.text)")
            let current = answer.decoded(ConflictAnswer.self)?.current
            #expect(current?.versions == versions, "\(answer.text)")
            #expect(current?.blob == landed[0].text, "\(answer.text)")
          }
          let revisions = try await everyRow(of: first).filter { $0.hasPrefix("revision ") }
          #expect(revisions.count == 1, "\(revisions)")
        }
      }
    }
  }
}
