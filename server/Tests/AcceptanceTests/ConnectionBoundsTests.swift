import Foundation
import NotesHTTP
import Testing

private func connection(to served: Served) throws -> RawConnection {
  try RawConnection(host: "127.0.0.1", port: try #require(served.client.baseURL.port))
}

private let halfAPut = Data(
  "PUT /v1/notes/\(noteA) HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1000\r\n\r\n{\"base\"".utf8
)

private let healthzRequest = Data("GET /healthz HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)

private let oneIsTheMost =
  "open connections: 1, the most there may be: another waits until one is closed"

private let changes = Data("GET /v1/changes?since=0 HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)

/// Bytes of a blob whose answer no buffer of the system's takes whole.
private let moreThanTheBuffers = 16 << 20

/// Returns the lines logged since the last look, once `isThere` holds for them.
private func lines(of served: Served, once isThere: ([String]) -> Bool) async throws -> [String] {
  var lines: [String] = []
  while !isThere(lines) {
    try await Task.sleep(for: .milliseconds(5))
    lines += served.loggedLines()
  }
  return lines
}

private func answeredChanges(_ lines: [String]) -> Int {
  lines.count { $0.hasPrefix("GET /v1/changes 200 ") }
}

private let aSecondIdleAndOneConnection = ConnectionBounds(
  longestIdle: .seconds(1), most: 1, longestStop: .seconds(30))

extension ServerAcceptance {
  /// Of the three requests on one connection the second's answer waits for the first's to be taken, and the idle time is not
  /// counted while an answer is owed, nor for a body that comes a byte now and then. Where the stop had no bound the run would
  /// go on, and the test end at its limit.
  @Test(
    arguments: ["three requests, no answer read", "a body a byte now and then", "half a body"])
  func aStopEndsWithinItsBoundWhateverAClientLeavesUndone(what: String) async throws {
    let bounds = ConnectionBounds(longestIdle: .seconds(600), most: 64, longestStop: .seconds(1))
    try await withOneEventLoop { loop in
      try await withServer(on: loop, bounds: bounds) { s in
        let client = try connection(to: s)
        defer { client.end() }
        var sending: Task<Void, any Error>?
        defer { sending?.cancel() }
        if what == "three requests, no answer read" {
          try await placeNotes(s, ofBytes: [moreThanTheBuffers])
          try await client.send(changes + changes + changes)
          _ = try await lines(of: s) { answeredChanges($0) == 2 }
        } else {
          try await client.send(halfAPut)
          try await waitUntilTheServerHasReadWhatWasSent(s)
          if what == "a body a byte now and then" {
            sending = Task {
              while true {
                try await client.send(Data(" ".utf8))
                try await Task.sleep(for: .milliseconds(50))
              }
            }
          }
        }
        let asked = ContinuousClock.now
        await s.listening.stop()
        try await theEnd(of: s.running)
        let took = ContinuousClock.now - asked
        // The log says the bound that was given, whatever the stop took
        #expect(
          took < ConnectionBounds.served.longestStop, "the stop took the deployed server's bound")
        sending?.cancel()
        if let sending { _ = try? await theEnd(of: sending) }
        let logged = s.loggedLines()
        #expect(
          logged.last
            == "the run was cancelled with requests unanswered, as a stop does after 1.0 seconds: their connections were closed",
          "\(logged)")
        if what != "three requests, no answer read" {
          #expect(logged.contains { $0.hasPrefix("PUT /v1/notes/\(noteA) 400 ") }, "\(logged)")
        }
      }
    }
  }

  /// Two saves wait at the stop's longest time, one begun and one behind it, as another connection holds the writer. Which is
  /// which the log tells while the writer is still held: a save that has not begun is refused at once. Neither client is
  /// answered.
  @Test func aSaveThatHasBegunAtTheStopsLongestTimeIsMadeWholeAndTheOneBehindItNotAtAll()
    async throws
  {
    let puts = PutsReached()
    // Longer than a save takes from the clock's reading to the writer, and shorter than the 10 seconds it waits for the lock
    let bounds = ConnectionBounds(longestIdle: .seconds(600), most: 64, longestStop: .seconds(3))
    try await withServer(now: puts.clock, bounds: bounds) { s in
      let clients = [try connection(to: s), try connection(to: s)]
      defer { for client in clients { client.end() } }
      let body = try noteBody(epoch: s.client.epoch, base: [:], deleted: false, blob: blobOf("x"))
      try await withTheWriterHeld(of: s) { endTheHold in
        _ = s.loggedLines()
        for (client, id) in zip(clients, [noteA, noteB]) {
          let head =
            "PUT /v1/notes/\(id) HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(body.count)\r\n\r\n"
          try await client.send(Data(head.utf8) + body)
        }
        try await puts.wait(for: 2)
        await s.listening.stop()
        let whileHeld = try await lines(of: s) { $0.contains { $0.hasPrefix("PUT ") } }
        #expect(whileHeld.count == 2, "\(whileHeld)")
        #expect(whileHeld.first == "write note: CancellationError()")
        let isARefused = whileHeld.last?.hasPrefix("PUT /v1/notes/\(noteA) 500 ") == true
        let (refused, begun) = isARefused ? (noteA, noteB) : (noteB, noteA)
        #expect(whileHeld.last?.hasPrefix("PUT /v1/notes/\(refused) 500 ") == true, "\(whileHeld)")

        endTheHold()
        try await theEnd(of: s.running)
        let afterwards = s.loggedLines()
        #expect(afterwards.count == 2, "\(afterwards)")
        #expect(afterwards.first?.hasPrefix("PUT /v1/notes/\(begun) 200 ") == true, "\(afterwards)")
        #expect(afterwards.last?.hasPrefix("the run was cancelled ") == true, "\(afterwards)")
        let rows = try await everyRow(of: s)
        #expect(rows.count == 2, "\(rows)")
        for kind in ["note", "revision"] {
          #expect(rows.contains { $0.hasPrefix("\(kind) '\(begun)'") }, "\(rows)")
        }
      }
      for client in clients {
        #expect(try await client.waitForTheClose().isEmpty, "a client was answered")
      }
    }
  }

  /// How much of the body that `Content-Length` names came before the server closed the connection.
  private func takenOfAnswer(_ received: Data) throws -> (bytes: Int, of: Int) {
    let headEnd = try #require(received.range(of: Data("\r\n\r\n".utf8)))
    let head = String(decoding: received[..<headEnd.lowerBound], as: UTF8.self)
    let length = try #require(head.firstMatch(of: /(?i)content-length: (\d+)/), "\(head)")
    return (received.count - headEnd.upperBound, try #require(Int(length.1)))
  }

  /// Such an answer does not hold a stop: its client asks again. Where it did, the run would end only as the stop's longest
  /// time came, which the log says.
  @Test func aStopCutsAnAnswerThatItsClientHasNotTakenWhole() async throws {
    try await withServer { s in
      try await placeNotes(s, ofBytes: [moreThanTheBuffers])
      let client = try connection(to: s)
      defer { client.end() }
      try await client.send(changes)
      _ = try await lines(of: s) { answeredChanges($0) == 1 }
      await s.listening.stop()
      try await theEnd(of: s.running)
      let logged = s.loggedLines()
      #expect(!logged.contains { $0.hasPrefix("the run was cancelled ") }, "\(logged)")
      let taken = try takenOfAnswer(try await client.waitForTheClose())
      #expect(taken.bytes < taken.of)
    }
  }

  /// The client reads on and on, and is cut: the bound is one of the whole answer, not of a pause in it. It reads so slowly
  /// that the whole would take it over ten times the idle time, from where the answer is ready to the close.
  @Test func anAnswerStillBeingTakenAfterTheLongestIdleTimeIsCut() async throws {
    let bounds = ConnectionBounds(longestIdle: .seconds(1), most: 64, longestStop: .seconds(30))
    try await withServer(bounds: bounds) { s in
      try await placeNotes(s, ofBytes: [2 * moreThanTheBuffers])
      let client = try connection(to: s)
      defer { client.end() }
      try await client.send(changes)
      _ = try await lines(of: s) { answeredChanges($0) == 1 }
      var received = Data()
      while let some = try await client.readSomeOrTheClose() {
        received += some
        try await Task.sleep(for: .milliseconds(20))
      }
      let taken = try takenOfAnswer(received)
      #expect(taken.bytes < taken.of)
    }
  }

  /// Each number of `ConnectionBounds.served` stands between two things that are not in this code.
  @Test func theServedBoundsHoldTheLargestAnswerCaddyAndSystemd() async throws {
    let bounds = ConnectionBounds.served
    try await withServer { s in
      let put = try await s.client.send(
        "PUT", "/v1/notes/\(noteA)", body: notePutBody(ofSize: maxBodyBytes, epoch: s.client.epoch))
      try #require(put.status == 200)
      let largest = try await s.client.changes(since: 0).body.count
      let bitsOnTheLine = Double(largest * 8) * 1.25
      let taken = Duration.seconds(bitsOnTheLine / 56_000)
      #expect(
        bounds.longestIdle > taken + .seconds(120),
        "the largest answer has \(largest) bytes and takes \(taken) over 56 kbit/s, the slowest line served, a quarter added for the line's own bytes: a device on such a line would never get past a page that is cut before. Then caddy keeps the connection idle for 2 minutes (its keepalive): a server that closes it sooner has caddy answer 502 to a PUT sent on it at that moment"
      )
    }
    #expect(
      bounds.most > 32,
      "caddy keeps up to 32 idle connections to a server (its keepalive_idle_conns_per_host): with no more served, they could leave none for the health check"
    )
    #expect(
      bounds.longestStop > .seconds(10),
      "a write waits up to 10 seconds for a lock that another process holds (OneSQLite): a stop is to let one that waited so be answered"
    )
    #expect(
      bounds.longestStop + .seconds(30) < .seconds(90),
      "systemd kills a service that has not stopped after 90 seconds (its DefaultTimeoutStopSec), and the store closes after the run, which may wait for a lock again"
    )
  }

  /// Sends `sent` on the one connection there may be, waits until `isThere` holds for the lines logged since, and
  /// returns the status of the next connection's answer, which comes once the first was closed. The next begins once the
  /// first was taken, as the system may hand over both at once.
  private func statusOfTheNext(
    _ s: Served, after sent: Data, once isThere: ([String]) -> Bool = { _ in true }
  ) async throws -> Int {
    let still = try connection(to: s)
    defer { still.end() }
    _ = try await lines(of: s) { $0.contains(oneIsTheMost) }
    try await still.send(sent)
    _ = try await lines(of: s, once: isThere)
    let next = try connection(to: s)
    defer { next.end() }
    try await next.send(healthzRequest)
    return try await next.readResponse().status
  }

  @Test(
    arguments: [
      ("nothing was sent", Data()),
      ("half a head was sent", Data("GET /healthz HT".utf8)),
      ("half a body was sent", halfAPut),
      ("a request was answered and none came after it", healthzRequest),
    ])
  func aConnectionOnWhichNothingComesIsClosedAfterTheLongestIdleTime(what: String, sent: Data)
    async throws
  {
    try await withServer(bounds: aSecondIdleAndOneConnection) { s in
      let status = try await statusOfTheNext(s, after: sent)
      #expect(status == 200, "\(what)")
      if sent == halfAPut {
        // It comes from the connection that was closed, so it may be later than the next one's answer
        _ = try await lines(of: s) {
          $0.contains {
            $0.hasPrefix("PUT /v1/notes/\(noteA) 400 ")
              && $0.hasSuffix(": the body could not be read to its end")
          }
        }
      }
    }
  }

  /// The idle time counts from where the server has the answer ready, which the request's line in the log tells: the read of
  /// a large blob before it is no part of what the next connection waits for.
  @Test func aConnectionWhoseAnswerIsNotTakenIsClosedAfterTheLongestIdleTime() async throws {
    try await withServer(bounds: aSecondIdleAndOneConnection) { s in
      try await placeNotes(s, ofBytes: [moreThanTheBuffers])
      let status = try await statusOfTheNext(s, after: changes) { answeredChanges($0) == 1 }
      #expect(status == 200)
    }
  }

  /// The second connection's request is there before each of the first's twenty, and answered after them all.
  @Test func aConnectionPastTheMostWaitsUntilOneIsClosedAndTheLogSaysSo() async throws {
    try await withServer(
      bounds: ConnectionBounds(longestIdle: .seconds(600), most: 1, longestStop: .seconds(30))
    ) { s in
      _ = s.loggedLines()
      let first = try connection(to: s)
      try await first.send(healthzRequest)
      #expect(try await first.readResponse().status == 200)
      let second = try connection(to: s)
      defer { second.end() }
      try await second.send(Data("GET /v1/second HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
      for _ in 0..<20 {
        try await first.send(healthzRequest)
        #expect(try await first.readResponse().status == 200)
      }
      first.end()
      #expect(try await second.readResponse().status == 404)
      let lines = s.loggedLines()
      #expect(lines.first == oneIsTheMost, "\(lines)")
      #expect(lines.filter { $0.hasPrefix("GET /healthz 200 ") }.count == 21, "\(lines)")
      #expect(lines.last?.hasPrefix("GET /v1/second 404 ") == true, "\(lines)")
    }
  }
}
