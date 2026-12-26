import Foundation
import Network
import NotesAPI
import Testing

struct LocalServerTests {
  @Test func aServerThatEndedIsHeldByNothingAndTakesNoCall() async throws {
    weak var held: LocalServer?
    let url: URL
    do {
      let server = try LocalServer(pieces: [])
      held = server
      url = try await server.start()
      await server.end()
    }
    #expect(held == nil, "the server and its listener hold each other")
    await #expect(throws: NotesAPIError.network) {
      try await URLSessionNotesAPI(baseURL: url).keyring()
    }
  }

  /// The other end closes with no error, before its request is whole.
  @Test(.timeLimit(.minutes(1))) func aRequestThatEndsBeforeItIsWholeIsGivenNoAnswer() async throws
  {
    let server = try LocalServer(pieces: [Data("{}".utf8)])
    defer { await server.end() }
    let url = try await server.start()
    let port = try #require(url.port.flatMap { NWEndpoint.Port(rawValue: UInt16($0)) })
    let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
    defer { client.cancel() }
    client.start(queue: DispatchQueue(label: "LocalServerTests"))
    client.send(
      content: Data("GET /v1/keyring HTTP/1.1\r\n".utf8), contentContext: .finalMessage,
      isComplete: true, completion: .idempotent)

    await #expect(throws: (any Error).self) { try await server.untilAPieceIsSent() }
    #expect(try await server.sent() == LocalServer.Sent(bytes: 0, isWhole: false))
  }
}
