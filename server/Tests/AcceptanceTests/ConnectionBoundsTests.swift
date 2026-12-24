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

/// The body goes on, a space at a time, until the server has read some of it, and stops as the stop is asked for: so the
/// idle time runs out after the stop. Where the server waits for the rest without end, the read of the close ends in an
/// error after its five seconds.
@Test func aStopWaitsForABodyThatStoppedHalfWayNoLongerThanTheLongestIdleTime() async throws {
  try await withServer(bounds: ConnectionBounds(longestIdle: .seconds(2), most: 64)) { s in
    let stopped = try connection(to: s)
    defer { stopped.end() }
    try await stopped.send(halfAPut)
    try await waitUntilTheServerHasReadWhatWasSent(s) { try await stopped.send(Data(" ".utf8)) }
    await s.listening.stop()
    let linesBefore = s.loggedLines()
    try #require(
      !linesBefore.contains { $0.hasPrefix("PUT ") }, "closed before the stop: \(linesBefore)")
    #expect(try await stopped.waitForTheClose().isEmpty)
    try await s.running.value
    let lines = s.loggedLines()
    #expect(
      lines.contains {
        $0.hasPrefix("PUT /v1/notes/\(noteA) 400 ")
          && $0.hasSuffix(": the body could not be read to its end")
      }, "\(lines)")
  }
}

/// The one connection there may be stands still, and the next is answered once it was closed for that. The next begins once
/// the first was taken, as the system may hand over both at once.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("nothing was sent", Data()),
    ("half a head was sent", Data("GET /healthz HT".utf8)),
    ("half a body was sent", halfAPut),
    ("a request was answered and none came after it", healthz),
    (
      "an answer larger than the system's buffers is not taken",
      Data("GET /v1/changes?since=0 HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
    ),
  ])
func aConnectionThatStandsStillIsClosedAfterTheLongestIdleTime(what: String, sent: Data)
  async throws
{
  try await withServer(bounds: ConnectionBounds(longestIdle: .seconds(1), most: 1)) { s in
    try await placeNotes(s, ofBytes: [40 << 20])
    let still = try connection(to: s)
    defer { still.end() }
    while !s.loggedLines().contains(oneIsTheMost) { try await Task.sleep(for: .milliseconds(5)) }
    try await still.send(sent)
    let next = try connection(to: s)
    defer { next.end() }
    try await next.send(healthz)
    #expect(try await next.readResponse().status == 200, "\(what)")
  }
}

/// The second connection's request is there before each of the first's twenty, and answered after them all.
@Test func aConnectionPastTheMostWaitsUntilOneIsClosedAndTheLogSaysSo() async throws {
  try await withServer(bounds: ConnectionBounds(longestIdle: .seconds(60), most: 1)) { s in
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
