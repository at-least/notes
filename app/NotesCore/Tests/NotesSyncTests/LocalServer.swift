import Foundation
import Network
import NotesSyncTestSupport

/// A server on 127.0.0.1 that answers the one request it gets with a body of `pieces`, each sent once the piece before it
/// was taken and `pause` has gone by, and says how much was taken before the other end closed. It takes at most
/// `bytesASecond` of the request, and answers once it has the whole. The test that starts it ends it: its listener holds it
/// until then.
actor LocalServer {
  struct Sent: Equatable {
    var bytes = 0
    /// False where the other end closed before the last piece.
    var isWhole = false
  }

  private let listener: NWListener
  private let queue = DispatchQueue(label: "LocalServer")
  private let pieces: [Data]
  private let pause: Duration
  private let bytesASecond: Int
  private var sending: Task<Sent, Never>?
  private var hasEnded = false
  private let (firstPiece, hasSentAPiece) = AsyncStream<Void>.makeStream()

  init(pieces: [Data], pause: Duration = .zero, taking bytesASecond: Int = 1 << 30) throws {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    listener = try NWListener(using: parameters)
    (self.pieces, self.pause, self.bytesASecond) = (pieces, pause, bytesASecond)
  }

  /// Listens, and gives the address once it does.
  func start() async throws -> URL {
    let (states, coming) = AsyncStream<NWListener.State>.makeStream()
    listener.stateUpdateHandler = { coming.yield($0) }
    listener.newConnectionHandler = { connection in Task { await self.answer(connection) } }
    listener.start(queue: queue)
    for await state in states {
      switch state {
      case .ready:
        guard let port = listener.port, let url = URL(string: "http://127.0.0.1:\(port.rawValue)")
        else { throw DidNot("the server that listens has no port") }
        return url
      case .failed(let error): throw error
      default: continue
      }
    }
    throw DidNot("the server ended before it listened")
  }

  /// Waits until the first piece of the body was taken.
  func untilAPieceIsSent() async throws {
    for await _ in firstPiece { return }
    throw DidNot("the server ended its answer before a piece of the body was sent")
  }

  /// What was sent of the body, once it is whole or the other end closed. A test that is cancelled, by its time limit too,
  /// ends the answer.
  func sent() async throws -> Sent {
    guard let sending else { throw DidNot("the server got no connection") }
    return await withTaskCancellationHandler {
      await sending.value
    } onCancel: {
      sending.cancel()
    }
  }

  /// Listens no more, and stops an answer that is being sent.
  func end() async {
    hasEnded = true
    listener.cancel()
    listener.newConnectionHandler = nil
    listener.stateUpdateHandler = nil
    sending?.cancel()
    _ = await sending?.value
  }

  private func answer(_ connection: NWConnection) {
    guard !hasEnded else { return connection.cancel() }
    connection.start(queue: queue)
    sending = Task {
      defer {
        connection.cancel()
        hasSentAPiece.finish()
      }
      var sent = Sent()
      do {
        // A receive and a send that wait for the other end hear of no cancellation but the connection's
        try await withTaskCancellationHandler {
          try await readRequest(connection)
          try await Self.send(
            Data(
              "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n".utf8),
            on: connection)
          for piece in pieces {
            try await Self.send(piece, on: connection)
            sent.bytes += piece.count
            hasSentAPiece.yield()
            if pause > .zero { try await Task.sleep(for: pause) }
          }
        } onCancel: {
          connection.cancel()
        }
      } catch {
        return sent
      }
      sent.isWhole = true
      return sent
    }
  }

  private func readRequest(_ connection: NWConnection) async throws {
    var request = Data()
    var length: Int?
    while length.map({ request.count < $0 }) ?? true {
      let part = try await Self.receive(connection)
      request.append(part)
      if length == nil, let end = request.firstRange(of: Data("\r\n\r\n".utf8)) {
        let head = String(decoding: request[..<end.lowerBound], as: UTF8.self).lowercased()
        let body = head.split(separator: "\r\n").first { $0.hasPrefix("content-length: ") }
        length = end.upperBound + (body.flatMap { Int($0.dropFirst(16)) } ?? 0)
      }
      try await Task.sleep(for: .seconds(Double(part.count) / Double(bytesASecond)))
    }
  }

  private static func receive(_ connection: NWConnection) async throws -> Data {
    try await withCheckedThrowingContinuation { (read: CheckedContinuation<Data, any Error>) in
      connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, _, error in
        if let data {
          read.resume(returning: data)
        } else {
          read.resume(
            throwing: error ?? DidNot("the other end closed before its request was whole"))
        }
      }
    }
  }

  private static func send(_ data: Data, on connection: NWConnection) async throws {
    try await withCheckedThrowingContinuation { (taken: CheckedContinuation<Void, any Error>) in
      connection.send(
        content: data,
        completion: .contentProcessed { error in
          taken.resume(with: error.map(Result.failure) ?? .success(()))
        })
    }
  }
}
