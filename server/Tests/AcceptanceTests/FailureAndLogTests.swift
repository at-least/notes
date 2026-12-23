import Foundation
import Logging
import NotesHTTP
import NotesStore
import ServerTestSupport
import Testing
import UnixSignals

private func changePage(_ answer: Answer) throws -> ChangesAnswer {
  try #require(answer.decoded(ChangesAnswer.self), "changes: \(answer.text)")
}

private func updatedAt(_ c: Client) async throws -> Int64 {
  try #require(
    changePage(try await c.changes(since: 0)).notes.first?.updatedAt, "no row in changes")
}

private func createBodies(_ puts: Int) -> [(id: String, body: Data)] {
  (0..<puts).map { i in
    let id = noteID(i)
    return (id, Data(#"{"base":{},"same_as_base":false,"deleted":false,"blob":"eA=="}"#.utf8))
  }
}

@Test func concurrentPutsAllSucceedAndAllComeBack() async throws {
  try await withServer { s in
    let puts = 16
    let bodies = createBodies(puts)
    try await withThrowingTaskGroup(of: Void.self) { group in
      for put in bodies {
        group.addTask {
          let answer = try await s.client.send("PUT", "/v1/notes/\(put.id)", body: put.body)
          #expect(try Array(answer.versions().values) == [1], "\(put.id): \(answer.text)")
        }
      }
      try await group.waitForAll()
    }
    let notes = try changePage(try await s.client.changes(since: 0)).notes
    #expect(notes.count == puts)
    #expect(Set(notes.map(\.id)) == Set(bodies.map(\.id)))
  }
}

@Test func aWriteIsNotCancelledByItsRequest() async throws {
  try await withServer { s in
    // Another connection holds the writer, so the request's write waits for it.
    try await withTheWriterHeld(of: s) {
      let port = try #require(s.client.baseURL.port)
      // The whole request goes out on a connection of the test's own, which is then closed at once: the client is
      // gone before the server can answer. (URLSession, cancelled on a clock, was sometimes gone before it had
      // sent anything, under the gate's load.)
      let connection = try RawConnection(host: "127.0.0.1", port: port)
      let body = try noteBody(base: [:], deleted: false, blob: blobOf("x"))
      let head =
        "PUT /v1/notes/\(noteA) HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(body.count)\r\n\r\n"
      try await connection.send(Data(head.utf8) + body)
      connection.end()
    }
    for _ in 0..<200 {
      let changes = try await s.client.changes(since: 0)
      if try changePage(changes).notes.map(\.id) == [noteA] { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("the write was not made")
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
    try await breakTheStore(s)
    for (operation, method, path, body, message) in [
      ("changes", "GET", "/v1/changes?since=0", nil, "read changes"),
      (
        "put note", "PUT", "/v1/notes/\(noteA)",
        try noteBody(base: [:], deleted: false, blob: blobOf("x")), "write note"
      ),
      ("get keyring", "GET", "/v1/keyring", nil, "read keyring"),
      (
        "put keyring", "PUT", "/v1/keyring", try keyringBody(base: 0, blob: blobOf("x")),
        "write keyring"
      ),
    ] {
      let answer = try await s.client.send(method, path, body: body)
      #expect(
        answer.status == 500, "\(operation) on a failed store: \(answer.status) \(answer.text)")
      #expect(
        answer.refusal == message, "\(operation) on a failed store: \(answer.status) \(answer.text)"
      )
      #expect(
        !answer.holds(key: "versions"),
        "\(operation) on a failed store: \(answer.status) \(answer.text)")
    }
  }
}

@Test func storeFailureIsLoggedWithItsCause() async throws {
  try await withServer { s in
    try await breakTheStore(s)
    for (operation, method, path, body) in [
      ("read changes", "GET", "/v1/changes?since=0", nil),
      (
        "write note", "PUT", "/v1/notes/\(noteA)",
        try noteBody(base: [:], deleted: false, blob: blobOf("x"))
      ),
      (
        "write note", "PUT", "/v1/notes/\(noteA)", try noteBody(base: [:], deleted: true, blob: nil)
      ),
      ("read keyring", "GET", "/v1/keyring", nil),
      ("write keyring", "PUT", "/v1/keyring", try keyringBody(base: 0, blob: blobOf("x"))),
    ] {
      _ = s.loggedLines()
      _ = try await s.client.send(method, path, body: body)
      // The store's line comes first; the request's own line follows it.
      let lines = s.loggedLines()
      let cause = try #require(lines.first, "\(method) \(path) logged no cause")
      let requestLine = try #require(
        lines.count == 2 ? lines.last : nil, "\(method) \(path) logged \(lines)")
      #expect(requestLine.hasPrefix(method + " "), "\(method) \(path) logged \(lines)")
      #expect(cause.hasPrefix(operation + ": "), "logged \(cause)")
      #expect(cause.count > operation.count + 2, "logged \(cause)")
    }
  }
}

@Test func eachRequestLeavesOneLogLine() async throws {
  try await withServer { s in
    let blob = "c2VjcmV0"
    let caddy = "203.0.113.7"
    // The start's own lines
    _ = s.loggedLines()
    for (forwardedFor, method, path, body, want) in [
      (
        "\(caddy)", "PUT", "/v1/notes/\(noteA)",
        #"{"base":{},"same_as_base":false,"deleted":false,"blob":"\#(blob)"}"#,
        #"^PUT /v1/notes/\#(noteA) 200 \d+ms from 203\.0\.113\.7$"#
      ),
      (
        "\(caddy)", "PUT", "/v1/notes/\(noteA)",
        #"{"base":{"e1":7},"same_as_base":false,"deleted":false,"blob":"\#(blob)"}"#,
        #"^PUT /v1/notes/\#(noteA) 409 \d+ms from 203\.0\.113\.7: base is behind the row in [0-9a-f]{32} \(none, the row 1\)$"#
      ),
      (
        "\(caddy)", "PUT", "/v1/notes/\(noteA)",
        #"{"base":{},"same_as_base":true,"deleted":false,"blob":"\#(blob)"}"#,
        #"^PUT /v1/notes/\#(noteA) 400 \d+ms from 203\.0\.113\.7: same_as_base must be false when base is \{\} or deleted is true$"#
      ),
      (
        "\(caddy)", "PUT", "/v1/keyring", #"{"base_version":0,"blob":"\#(blob)"}"#,
        #"^PUT /v1/keyring 200 \d+ms from 203\.0\.113\.7$"#
      ),
      (
        "\(caddy)", "PUT", "/v1/keyring", #"{"base_version":3,"blob":"\#(blob)"}"#,
        #"^PUT /v1/keyring 409 \d+ms from 203\.0\.113\.7: base_version 3, stored 1$"#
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
      let lines = s.loggedLines()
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
    _ = s.loggedLines()
    for (path, named) in [
      (start, start), (start + "a", "\(start)… (61 characters)"),
      (start + String(repeating: "a", count: 70_000), "\(start)… (70060 characters)"),
    ] {
      let answer = try await s.client.sendRaw("GET", path)
      #expect(answer.status == 404)
      #expect(answer.refusal == "GET \(named) was asked for, and this server has no such path")
      let lines = s.loggedLines()
      #expect(lines.count == 1, "\(lines)")
      #expect(lines.first?.hasPrefix("GET \(named) 404 ") == true, "\(lines)")
    }
  }
}

/// The framework answers a head that its HTTP parser refuses, and the server never sees it. The log rests on that: a path and a
/// `since` are written there as they were sent, and no target that is taken holds a line break or an escape. A head of the
/// very size and the very number of headers that are taken gets the server's own answer.
@Test func aHeadHTTPCannotParseGetsA400OfNoBodyAndLeavesNoLogLineAndTheLargestOneTheServersAnswer()
  async throws
{
  try await withServer { s in
    _ = s.loggedLines()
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
      requests.append(("the byte \(byte) in a path", Data("GET /v1/a".utf8) + [byte, 0x61] + end))
      requests.append(
        ("the byte \(byte) in a since", Data("GET /v1/changes?since=1".utf8) + [byte, 0x61] + end))
    }
    for (what, request) in requests {
      let answer = try await s.client.sendRaw(request)
      #expect(answer.status == 400, "\(what): \(answer.status) \(answer.text)")
      #expect(answer.body.isEmpty, "\(what): \(answer.text)")
      #expect(s.loggedLines().isEmpty, "\(what)")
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
      #expect(s.loggedLines().count == 1, "\(what)")
    }
  }
}

/// The head is handed on before the body is read, so this one is the server's to answer.
@Test func aBodyHTTPCannotParseIsRefusedByTheServerInOneLogLine() async throws {
  try await withServer { s in
    _ = s.loggedLines()
    let head =
      "PUT /v1/notes/\(noteA) HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n"
    let answer = try await s.client.sendRaw(Data((head + "zz\r\n").utf8))
    #expect(answer.status == 400, "\(answer.text)")
    #expect(answer.refusal == "the body could not be read to its end", "\(answer.text)")
    let lines = s.loggedLines()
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
    _ = s.loggedLines()
    let answer = try await s.client.putNote(
      id: noteA, base: ["e1": 2, "e3": 9, "sentalone": 4], blob: blobOf("y"))
    #expect(answer.status == 409, "\(answer.text)")
    let lines = s.loggedLines()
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
    let four = "e1 (none, the row 1), e2 (1, the row 2), e3 (none, the row 3), e4 (none, the row 4)"
    let refused: [(base: [String: Int64], reason: String)] = [
      (["e2": 1], "\(four) and 2 more"),
      (["e2": 1, "e5": 5, "e6": 6], four),
    ]
    for (base, reason) in refused {
      _ = s.loggedLines()
      let answer = try await s.client.putNote(id: noteA, base: base, blob: blobOf("y"))
      #expect(answer.status == 409, "\(answer.text)")
      let lines = s.loggedLines()
      let line = try #require(lines.count == 1 ? lines.first : nil, "logged \(lines)")
      #expect(line.hasSuffix(": base is behind the row in \(reason)"), "logged \(line)")
    }
  }
}

@Test func refusalsAreNotHTMLEscaped() async throws {
  try await withServer { s in
    let answer = try await s.client.send(
      "PUT", "/v1/keyring", body: Data(#"{"base_version":-1,"blob":"eA=="}"#.utf8))
    #expect(answer.text == #"{"error":"base_version must be >= 0"}"# + "\n")
  }
}

@Test func serveStampsMillisecondsAndAFreshEpochPerStart() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let epoch1 = try await withServer(database: path) { s in
      #expect(
        try await s.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).status == 200, "create"
      )
      let stamped = try await updatedAt(s.client)
      let now = wallClock()
      #expect((now - 30_000...now + 30_000).contains(stamped), "\(stamped) against now \(now)")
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
    try await withServer(database: path) { first in
      try await withServer(database: path) { second in
        let servers = [first, second]
        let bodies = createBodies(32)
        try await withThrowingTaskGroup(of: Void.self) { group in
          for (i, put) in bodies.enumerated() {
            group.addTask {
              let answer = try await servers[i % 2].client.send(
                "PUT", "/v1/notes/\(put.id)", body: put.body)
              #expect(
                try Array(answer.versions().values) == [1],
                "create \(put.id) on server \(i % 2): \(answer.text)")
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

/// That a note's saves in one epoch are one chain rests on it. The puts are sent while another connection holds the
/// writer, so a server that looked at the row before its write began would find none for every one of them. Each client
/// has fewer than the six connections URLSession opens to one server, so that none waits for another's answer.
@Test func ofPutsOfOneNoteFromOneBaseSentSideBySideOneLands() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await withServer(database: path) { first in
      try await withServer(database: path) { second in
        let texts = (0..<8).map { blobOf("text \($0)") }
        var answers: [(text: Data, answer: Answer)] = []
        try await withTheWriterHeld(of: first) {
          answers = try await withThrowingTaskGroup(of: (text: Data, answer: Answer).self) {
            group in
            for (i, text) in texts.enumerated() {
              let client = (i % 2 == 0 ? first : second).client
              group.addTask {
                (text, try await client.putNote(id: noteA, base: [:], blob: text))
              }
            }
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

@Test func serveClosesItsDatabaseWhenItStops() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await withServer(database: path) { served async throws in
      #expect(
        try await served.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).status == 200,
        "create")
      #expect(
        FileManager.default.fileExists(atPath: path + "-wal"),
        "the served database kept no -wal file")
      await served.stop()
      #expect(
        !FileManager.default.fileExists(atPath: path + "-wal"),
        "after serve stopped the database was left open")
    }
  }
}

/// The deployed server is stopped by its unit's signal: `run` then ends without an error, and closes the database.
@Test func serveEndsOnItsSignalAndClosesItsDatabase() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await withServer(database: path, signals: [.sigusr1]) { served async throws in
      #expect(
        try await served.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).status == 200,
        "create")
      #expect(
        FileManager.default.fileExists(atPath: path + "-wal"),
        "the served database kept no -wal file")
      // To the process, as its unit's stop is, not to the calling thread: on Linux a thread-directed signal is ignored
      // where it lands (the signal's source made it SIG_IGN) and never reaches the thread waiting for it.
      kill(getpid(), SIGUSR1)
      do {
        try await served.running.value
      } catch {
        Issue.record("run ended with \(error)")
      }
      #expect(
        !FileManager.default.fileExists(atPath: path + "-wal"),
        "run ended and left the database open")
    }
  }
}

/// Of this suite's own harness: a test cancelled while its server starts leaves no server over the folder it removes.
@Test func aServerWhoseStartIsCancelledIsStoppedAndItsStoreClosed() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await withStore(at: path) { store in
      let start = Task {
        while !Task.isCancelled { await Task.yield() }
        _ = try await serve(store: store, databasePath: path, lines: KeptLines())
      }
      start.cancel()
      await #expect(throws: CancellationError.self) { try await start.value }
      #expect(!FileManager.default.fileExists(atPath: path + "-wal"), "the store was left open")
    }
  }
}
