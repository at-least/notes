import Foundation
import NotesHTTP
import Testing

private func connection(to served: Served) throws -> RawConnection {
  try RawConnection(host: "127.0.0.1", port: try #require(served.client.baseURL.port))
}

private let halfAPut = Data(
  "PUT /v1/notes/\(noteA) HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1000\r\n\r\n{\"base\"".utf8
)

private let healthz = Data("GET /healthz HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)

private let oneIsTheMost =
  "open connections: 1, the most there may be: another waits until one is closed"

private let changes = Data("GET /v1/changes?since=0 HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)

/// Bytes of a blob whose answer no buffer of the system's takes whole.
private let moreThanTheBuffers = 16 << 20

/// Whether the server's run ended within `limit`, which only a run that goes on waits for.
private func hasEnded(_ served: Served, within limit: Duration) async throws -> Bool {
  let (ends, end) = AsyncStream.makeStream(of: Bool.self)
  let ended = Task {
    _ = await served.running.result
    end.yield(true)
  }
  let waited = Task {
    try await Task.sleep(for: limit)
    end.yield(false)
  }
  defer {
    ended.cancel()
    waited.cancel()
  }
  for await hasEnded in ends { return hasEnded }
  throw CancellationError()
}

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

/// Of the three requests on one connection the second's answer waits for the first's to be taken, and the idle time is not
/// counted while an answer is owed, nor for a body that comes a byte now and then.
@Test(
  .timeLimit(.minutes(1)),
  arguments: ["three requests, no answer read", "a body a byte now and then", "half a body"])
func aStopEndsWithinItsBoundWhateverAClientLeavesUndone(what: String) async throws {
  let bounds = ConnectionBounds(longestIdle: .seconds(600), most: 64, longestStop: .seconds(1))
  try await withOneEventLoop { loop in
    try await withServer(on: loop, bounds: bounds) { s in
      let client = try connection(to: s)
      defer { client.end() }
      var sending: Task<Void, any Error>?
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
      await s.listening.stop()
      let ended = try await hasEnded(s, within: .seconds(10))
      sending?.cancel()
      _ = await sending?.result
      try #require(ended, "the run went on past the stop's longest time")
      try await s.running.value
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

/// How much of the body that `Content-Length` names came before the server closed the connection.
private func takenOfAnswer(_ received: Data) throws -> (bytes: Int, of: Int) {
  let headEnd = try #require(received.range(of: Data("\r\n\r\n".utf8)))
  let head = String(decoding: received[..<headEnd.lowerBound], as: UTF8.self)
  let length = try #require(head.firstMatch(of: /(?i)content-length: (\d+)/), "\(head)")
  return (received.count - headEnd.upperBound, try #require(Int(length.1)))
}

/// Such an answer does not hold a stop: its client asks again.
@Test(.timeLimit(.minutes(1)))
func aStopCutsAnAnswerThatItsClientHasNotTakenWhole() async throws {
  try await withServer { s in
    try await placeNotes(s, ofBytes: [moreThanTheBuffers])
    let client = try connection(to: s)
    defer { client.end() }
    try await client.send(changes)
    _ = try await lines(of: s) { answeredChanges($0) == 1 }
    await s.listening.stop()
    #expect(try await hasEnded(s, within: .seconds(10)))
    let taken = try takenOfAnswer(try await client.waitForTheClose())
    #expect(taken.bytes < taken.of)
  }
}

/// The client reads on and on, and is cut: the bound is one of the whole answer, not of a pause in it.
@Test func anAnswerStillBeingTakenAfterTheLongestIdleTimeIsCut() async throws {
  let bounds = ConnectionBounds(longestIdle: .seconds(1), most: 64, longestStop: .seconds(30))
  try await withServer(bounds: bounds) { s in
    try await placeNotes(s, ofBytes: [2 * moreThanTheBuffers])
    let client = try connection(to: s)
    defer { client.end() }
    try await client.send(changes)
    var received = Data()
    let began = ContinuousClock.now
    while ContinuousClock.now - began < .seconds(2) {
      received += try await client.readSome()
      try await Task.sleep(for: .milliseconds(20))
    }
    received += try await client.waitForTheClose()
    let taken = try takenOfAnswer(received)
    #expect(taken.bytes < taken.of)
  }
}

/// Each number of `ConnectionBounds.served` stands between two things that are not in this code.
@Test func theServedBoundsHoldTheLargestAnswerCaddyAndSystemd() async throws {
  let bounds = ConnectionBounds.served
  try await withServer { s in
    let put = try await s.client.send(
      "PUT", "/v1/notes/\(noteA)", body: notePutBody(ofSize: maxBodyBytes))
    try #require(put.status == 200)
    let largest = try await s.client.changes(since: 0).body.count
    let bitsASecond = Double(largest * 8) / (bounds.longestIdle / .seconds(1))
    #expect(
      bitsASecond <= 56_000,
      "the largest answer has \(largest) bytes and is to be taken whole over 56 kbit/s, the slowest line served, within longestIdle: a device on such a line would never get past that page"
    )
  }
  #expect(
    bounds.longestIdle > .seconds(120),
    "caddy keeps an idle connection for 2 minutes (its keepalive): a server that closes one sooner has caddy answer 502 to a PUT sent on it at that moment"
  )
  #expect(
    bounds.most > 32,
    "caddy keeps up to 32 idle connections to a server (its keepalive_idle_conns_per_host): with no more served, they could leave none for the health check"
  )
  #expect(
    bounds.longestStop > .seconds(10),
    "a write waits up to 10 seconds for a lock (OneSQLite): a stop is to let it be answered")
  #expect(
    bounds.longestStop + .seconds(30) < .seconds(90),
    "systemd kills a service that has not stopped after 90 seconds (its DefaultTimeoutStopSec), and the store closes after the run, which may wait for a lock again"
  )
}

/// Sends `sent` on the one connection there may be, waits until `isThere` holds for the lines logged since, and returns the
/// status of the next connection's answer, which comes once the first was closed. The next begins once the first was
/// taken, as the system may hand over both at once.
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
  try await next.send(healthz)
  return try await next.readResponse().status
}

private let aSecondIdleAndOneConnection = ConnectionBounds(
  longestIdle: .seconds(1), most: 1, longestStop: .seconds(30))

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("nothing was sent", Data()),
    ("half a head was sent", Data("GET /healthz HT".utf8)),
    ("half a body was sent", halfAPut),
    ("a request was answered and none came after it", healthz),
  ])
func aConnectionOnWhichNothingComesIsClosedAfterTheLongestIdleTime(what: String, sent: Data)
  async throws
{
  try await withServer(bounds: aSecondIdleAndOneConnection) { s in
    let status = try await statusOfTheNext(s, after: sent)
    #expect(status == 200, "\(what)")
  }
}

/// The idle time counts from where the server has the answer ready, which the request's line in the log tells: the read of
/// a large blob before it is no part of what the next connection waits for.
@Test(.timeLimit(.minutes(1)))
func aConnectionWhoseAnswerIsNotTakenIsClosedAfterTheLongestIdleTime() async throws {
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
    try await first.send(healthz)
    #expect(try await first.readResponse().status == 200)
    let second = try connection(to: s)
    defer { second.end() }
    try await second.send(Data("GET /v1/second HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
    for _ in 0..<20 {
      try await first.send(healthz)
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
