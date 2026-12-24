import Foundation
import Testing

/// A PUT's body of exactly `size` bytes, its blob as long as the room left.
func notePutBody(ofSize size: Int, epoch: String) -> Data {
  let fixed = Data(
    #"{"epoch":"\#(epoch)","base":{},"same_as_base":false,"deleted":false,"blob":""}"#.utf8
  ).count
  let b64 = size - fixed
  let pad = b64 % 4
  let blob = Data(repeating: 0, count: (b64 - pad) / 4 * 3)
  let text =
    "{\"epoch\":\"\(epoch)\",\"base\":{}" + String(repeating: " ", count: pad)
    + ",\"same_as_base\":false,\"deleted\":false,\"blob\":\""
    + blob.base64EncodedString() + "\"}"
  return Data(text.utf8)
}

private func putHead(_ path: String, contentLength: Int) -> Data {
  Data("PUT \(path) HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(contentLength)\r\n\r\n".utf8)
}

extension ServerAcceptance {
  @Test func bodyOver4MiBIs413() async throws {
    try await withServer { s in
      let answer = try await s.client.putNote(
        id: noteA, base: [:], blob: Data(repeating: 120, count: 5 << 20))
      #expect(answer.status == 413, "\(answer.status) \(answer.text)")
      #expect(answer.refusal == "body over 4 MiB", "\(answer.status) \(answer.text)")
    }
  }

  @Test func bodyUnder4MiBIsAccepted() async throws {
    try await withServer { s in
      let answer = try await s.client.putNote(
        id: noteA, base: [:], blob: Data(repeating: 120, count: 3_000_000))
      #expect(answer.status == 200, "a body of about 4,000,000 bytes: \(answer.status)")
      #expect(try Array(answer.versions().values) == [1])
    }
  }

  @Test func bodyCapIs4MiBToTheByte() async throws {
    try await withServer { s in
      let port = try #require(s.client.baseURL.port)
      let connection = try RawConnection(host: "127.0.0.1", port: port)
      defer { connection.end() }

      let limit = Data(
        putHead("/v1/notes/\(noteA)", contentLength: 4 << 20)
          + notePutBody(ofSize: 4 << 20, epoch: s.client.epoch))
      try await connection.send(limit)
      let accepted = try await connection.readResponse()
      #expect(accepted.status == 200, "a 4,194,304-byte body: \(accepted.status) \(accepted.text)")
      #expect(try Array(accepted.versions().values) == [1])

      // The same connection: the cap reads the body to its end, so it stays for the client's next request.
      let oversized = 4 << 20 + 1
      let over = Data(
        putHead("/v1/notes/\(noteB)", contentLength: oversized)
          + notePutBody(ofSize: oversized, epoch: s.client.epoch))
      try await connection.send(over)
      let refused = try await connection.readResponse()
      #expect(refused.status == 413, "\(refused.status) \(refused.text)")
      #expect(refused.refusal == "body over 4 MiB", "\(refused.status) \(refused.text)")
      try await connection.send(Data("GET /healthz HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
      let kept = try await connection.readResponse()
      #expect(kept.status == 200, "the connection was not kept: \(kept.status)")
      #expect(kept.text == "ok\n", "the connection was not kept: \(kept.status)")
    }
  }
}
