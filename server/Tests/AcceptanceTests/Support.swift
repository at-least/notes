import Foundation
import Hummingbird
import Logging
import NIOCore
import NotesHTTP
import NotesStore
import OneDB
import Synchronization
import Testing
import UnixSignals

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

struct DidNot: Error, CustomStringConvertible {
  let description: String

  init(_ description: String) {
    self.description = description
  }
}

/// The server's log lines, kept for the test that reads them.
final class KeptLines: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []

  /// The lines logged since this was last asked.
  func take() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    let taken = lines
    lines = []
    return taken
  }

  func keep(_ line: String) {
    lock.lock()
    lines.append(line)
    lock.unlock()
  }
}

/// A log handler keeping every line it is given in a `KeptLines`. One per logger, since a logger's level is its
/// handler's.
final class KeptLog: LogHandler, @unchecked Sendable {
  private let lines: KeptLines
  var logLevel: Logger.Level = .trace

  init(_ lines: KeptLines) {
    self.lines = lines
  }

  func log(event: LogEvent) {
    lines.keep("\(event.message)")
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { nil }
    set {}
  }

  var metadata: Logger.Metadata {
    get { [:] }
    set {}
  }
}

/// A server over one database, on a port the system picked, until `stop`, which removes the database's folder.
struct Served: Sendable {
  let client: Client
  let databasePath: String
  private let folder: URL?
  private let lines: KeptLines
  private let listening: Listening
  /// Ends once `run` did: with nil, or the error `run` threw.
  let running: Task<Void, any Error>

  init(
    client: Client, databasePath: String, folder: URL?, lines: KeptLines, listening: Listening,
    running: Task<Void, any Error>
  ) {
    self.client = client
    self.databasePath = databasePath
    self.folder = folder
    self.lines = lines
    self.listening = listening
    self.running = running
  }

  /// The lines the server logged since this was last asked.
  func loggedLines() -> [String] {
    lines.take()
  }

  func stop() async {
    await listening.stop()
    _ = try? await running.value
  }

  /// Stops the server and removes the database's folder: for a server no later one opens that database.
  func stopAndRemoveDatabase() async {
    await stop()
    if let folder {
      try? FileManager.default.removeItem(at: folder)
    }
  }
}

/// A clock a test moves: each reading is one past the one before.
final class Stamps: Sendable {
  private let next: Mutex<Int64>

  init(from first: Int64) {
    next = Mutex(first)
  }

  func stamp() -> Int64 {
    next.withLock { stamp in
      stamp += 1
      return stamp
    }
  }
}

/// Serves `store` on a port the system picked, stamped by `now`, and waits until it listens.
func serve(
  store: Store, databasePath: String, folder: URL? = nil,
  now: @escaping @Sendable () -> Int64 = wallClock,
  signals: [UnixSignal] = []
) async throws -> Served {
  let lines = KeptLines()
  var logger = Logger(label: "notes", factory: { _ in KeptLog(lines) })
  logger.logLevel = .info
  var hummingbirdLogger = Logger(label: "hummingbird", factory: { _ in KeptLog(lines) })
  hummingbirdLogger.logLevel = .warning
  let port = Mutex<Int?>(nil)
  let listening = try await listen(
    Server(store: store, now: now, log: logger), host: "127.0.0.1", port: 0,
    // The server's lines are kept from info up; Hummingbird's, kept through the same lines, from warnings up
    logger: hummingbirdLogger, signals: signals
  ) { bound in
    port.withLock { $0 = bound }
  }
  let running = Task { try await listening.run() }
  for _ in 0..<5_000 {
    if let bound = port.withLock({ $0 }) {
      let base = try #require(URL(string: "http://127.0.0.1:\(bound)"))
      return Served(
        client: Client(baseURL: base), databasePath: databasePath, folder: folder, lines: lines,
        listening: listening, running: running)
    }
    try await Task.sleep(for: .milliseconds(1))
  }
  await listening.stop()
  throw DidNot("the server did not listen in 5 s")
}

/// Serves a new database in a folder of its own.
func serve(now: @escaping @Sendable () -> Int64 = wallClock) async throws -> Served {
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("notes-acc-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  return try await serve(database: directory.appendingPathComponent("notes.db").path, now: now)
}

func serve(
  database path: String, now: @escaping @Sendable () -> Int64 = wallClock,
  signals: [UnixSignal] = []
) async throws -> Served {
  let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
  let store = try await Store(path: path)
  return try await serve(
    store: store, databasePath: path, folder: folder, now: now, signals: signals)
}

/// Runs `test` over a server that is stopped once it returns or throws.
func withServer(
  now: @escaping @Sendable () -> Int64 = wallClock, _ test: (Served) async throws -> Void
) async throws {
  let served = try await serve(now: now)
  try await withServer(served, test)
}

func withServer(database path: String, _ test: (Served) async throws -> Void) async throws {
  let served = try await serve(database: path)
  try await withServer(served, test)
}

private func withServer(_ served: Served, _ test: (Served) async throws -> Void) async throws {
  do {
    try await test(served)
  } catch {
    await served.stopAndRemoveDatabase()
    throw error
  }
  await served.stopAndRemoveDatabase()
}

/// What the server answered.
struct Answer: Sendable {
  let status: Int
  let headers: [String: String]
  let body: Data

  var text: String {
    String(decoding: body, as: UTF8.self)
  }

  func decoded<T: Decodable>(_ type: T.Type = T.self) -> T? {
    try? JSONDecoder().decode(T.self, from: body)
  }

  /// The message of an error body, nil when the body is none.
  var refusal: String? {
    decoded(Refusal.self)?.error
  }

  /// Whether `key` is in the body's object, whatever its value.
  func holds(key: String) -> Bool {
    (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?.keys.contains(key) ?? false
  }
}

private struct Refusal: Decodable {
  var error: String
}

struct VersionAnswer: Decodable, Equatable {
  var version: Int64
}

struct ConflictAnswer: Decodable {
  var current: WireNote?
}

struct ChangesAnswer: Decodable {
  var epoch: String
  var notes: [WireNote]
  var next: Int64
  var more: Bool
}

/// A note row as the app reads it off the wire: `blob` must be there, null or not, as the app's own decoder
/// insists (NotesAPI's `NoteRow` throws on a row without the key). The server's `NoteRow` would not see it missing.
struct WireNote: Decodable, Equatable {
  var id: String
  var version: Int64
  var deleted: Bool
  var blob: Data?
  var updatedAt: Int64

  private enum CodingKeys: String, CodingKey {
    case id, version, deleted, blob
    case updatedAt = "updated_at"
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    version = try container.decode(Int64.self, forKey: .version)
    deleted = try container.decode(Bool.self, forKey: .deleted)
    guard container.contains(.blob) else {
      throw DecodingError.keyNotFound(
        CodingKeys.blob,
        DecodingError.Context(
          codingPath: decoder.codingPath, debugDescription: "blob is missing from the row"))
    }
    blob = try container.decodeIfPresent(Data.self, forKey: .blob)
    updatedAt = try container.decode(Int64.self, forKey: .updatedAt)
  }
}

/// A client of the server, as caddy reaches it: from the loopback, with the app's address in `X-Forwarded-For`.
struct Client: Sendable {
  let baseURL: URL
  private let session = URLSession(configuration: .ephemeral)

  func send(_ method: String, _ path: String, body: Data? = nil, from forwardedFor: String? = nil)
    async throws
    -> Answer
  {
    var request = URLRequest(url: try #require(URL(string: baseURL.absoluteString + path)))
    request.httpMethod = method
    request.httpBody = body
    if let forwardedFor {
      request.setValue(forwardedFor, forHTTPHeaderField: "X-Forwarded-For")
    }
    let (data, response) = try await session.data(for: request)
    let http = try #require(response as? HTTPURLResponse)
    var headers: [String: String] = [:]
    for (name, value) in http.allHeaderFields {
      headers["\(name)".lowercased()] = "\(value)"
    }
    return Answer(status: http.statusCode, headers: headers, body: data)
  }

  func putNote(id: String, base: Int64, blob: Data) async throws -> Answer {
    let body: Data = try JSONSerialization.data(withJSONObject: [
      "base_version": base, "deleted": false, "blob": blob.base64EncodedString(),
    ])
    return try await send("PUT", "/v1/notes/\(id)", body: body)
  }

  func deleteNote(id: String, base: Int64) async throws -> Answer {
    let body: Data = try JSONSerialization.data(withJSONObject: [
      "base_version": base, "deleted": true, "blob": NSNull(),
    ])
    return try await send("PUT", "/v1/notes/\(id)", body: body)
  }

  func putKeyring(base: Int64, blob: Data) async throws -> Answer {
    try await send("PUT", "/v1/keyring", body: try keyringBody(base: base, blob: blob))
  }

  func changes(since: Int64) async throws -> Answer {
    try await send("GET", "/v1/changes?since=\(since)")
  }
}

func newDatabasePath() throws -> String {
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("notes-acc-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  return directory.appendingPathComponent("notes.db").path
}

/// Statements on the served database from outside the server, through a connection of the test's own.
func statements(_ served: Served, _ sql: [String]) async throws {
  let db = try SQLiteDatabase(path: served.databasePath, file: .mustExist)
  do {
    try await db.write { tx in
      for statement in sql {
        try tx.execute(SQL(trusted: statement))
      }
    }
    await db.close()
  } catch {
    await db.close()
    throw error
  }
}

/// The tables the server answers from are gone: every store call fails, as on a database that cannot be read.
func breakTheStore(_ served: Served) async throws {
  try await statements(served, ["DROP TABLE notes", "DROP TABLE revisions", "DROP TABLE keyring"])
}

/// Makes every commit of a note's write refused: a trigger on `revisions` inserts a row that breaks a deferred
/// foreign key, which SQLite raises at the commit.
func refuseCommitsOfRevisions(_ served: Served) async throws {
  try await statements(
    served,
    [
      "CREATE TABLE deferred (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES deferred(id) DEFERRABLE INITIALLY DEFERRED)",
      "CREATE TRIGGER refuse_commit AFTER INSERT ON revisions BEGIN INSERT INTO deferred VALUES (1, 2); END",
    ])
}

/// Another connection holding the served database's writer: a write the server makes meanwhile waits for it.
/// The hold lasts its `seconds`; `end` waits them out and closes the connection.
final class WriterHold: Sendable {
  private let holder: SQLiteDatabase
  private let held: Task<Void, any Error>

  init(of served: Served, for seconds: Double) async throws {
    let holder = try SQLiteDatabase(path: served.databasePath, file: .mustExist)
    self.holder = holder
    held = Task { try await holder.write { _ in Thread.sleep(forTimeInterval: seconds) } }
    try await Task.sleep(for: .milliseconds(50))
  }

  func end() async {
    _ = try? await held.value
    await holder.close()
  }
}

func holdTheWriter(of served: Served, for seconds: Double = 1) async throws -> WriterHold {
  try await WriterHold(of: served, for: seconds)
}

/// A PUT's body with its fields as the app sends them.
func noteBody(base: Int64, deleted: Bool, blob: Data?) throws -> Data {
  let blobJSON: Any = blob.map { $0.base64EncodedString() } ?? NSNull()
  return try JSONSerialization.data(withJSONObject: [
    "base_version": base, "deleted": deleted, "blob": blobJSON,
  ])
}

func keyringBody(base: Int64, blob: Data?) throws -> Data {
  let blobJSON: Any = blob.map { $0.base64EncodedString() } ?? NSNull()
  return try JSONSerialization.data(withJSONObject: ["base_version": base, "blob": blobJSON])
}

/// A note id whose two variable groups are `number` in hex, zero-padded to a UUID's widths.
func noteID(_ number: Int) -> String {
  func padded(_ width: Int) -> String {
    let hex = String(number, radix: 16)
    return String(repeating: "0", count: width - hex.count) + hex
  }
  return "0b79ec50-\(padded(4))-4fbd-8654-\(padded(12))"
}

let noteA = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
let noteB = "0b79ec50-2222-4fbd-8654-4566a6b1a222"

func blobOf(_ text: String) -> Data {
  Data(text.utf8)
}

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// One TCP connection of the test's own, for what URLSession keeps to itself: whether the server kept it.
///
/// Each pointer is into an address, a socket option or a byte buffer that outlives the call it is given to, and
/// never leaves it; the socket is used by one test at a time.
final class RawConnection: @unchecked Sendable {
  private let descriptor: Int32

  init(host: String, port: Int) throws {
    #if canImport(Darwin)
      let stream = SOCK_STREAM
    #else
      let stream = Int32(SOCK_STREAM.rawValue)
    #endif
    descriptor = socket(AF_INET, stream, 0)
    guard descriptor >= 0 else { throw DidNot("socket: errno \(errno)") }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(port).bigEndian
    address.sin_addr.s_addr = unsafe inet_addr(host)
    let connected = withUnsafePointer(to: &address) {
      unsafe $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        unsafe connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard connected == 0 else {
      close(descriptor)
      throw DidNot("connect: errno \(errno)")
    }
    // A read with nothing to read ends in error after this long, never in a wait without end
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    _ = unsafe setsockopt(
      descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
  }

  func send(_ bytes: Data) throws {
    // How many bytes were left unwritten, or nil once all were. errno is read after the pointer's use ends.
    let unsent = unsafe bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Int? in
      var sent = 0
      while sent < buffer.count {
        guard let base = buffer.baseAddress else { return 0 }
        let written = unsafe write(descriptor, base + sent, buffer.count - sent)
        guard written > 0 else { return buffer.count - sent }
        sent += written
      }
      return nil
    }
    if let unsent {
      throw DidNot("\(unsent) bytes were not written: errno \(errno)")
    }
  }

  /// Reads one response: its head, then as many body bytes as `Content-Length` names. Nothing to read for five
  /// seconds is an error (the socket's own timeout), not a wait without end.
  func readResponse() throws -> Answer {
    var received = Data()
    let headEnd = Data("\r\n\r\n".utf8)
    while received.range(of: headEnd) == nil {
      received += try readSome()
    }
    let headEndRange = try #require(received.range(of: headEnd))
    var lines = String(decoding: received[..<headEndRange.lowerBound], as: UTF8.self).components(
      separatedBy: "\r\n")
    let statusLine = lines.removeFirst()
    var headers: [String: String] = [:]
    for line in lines {
      let parts = line.split(separator: ":", maxSplits: 1)
      if parts.count == 2 {
        headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
      }
    }
    let length = Int(headers["content-length"] ?? "") ?? 0
    var body = received[headEndRange.upperBound...]
    while body.count < length {
      body += try readSome()
    }
    let status = try #require(
      statusLine.split(separator: " ").dropFirst().first.flatMap { Int($0) })
    return Answer(status: status, headers: headers, body: Data(body.prefix(length)))
  }

  private func readSome() throws -> Data {
    var buffer = [UInt8](repeating: 0, count: 65_536)
    let count = buffer.withUnsafeMutableBytes { unsafe read(descriptor, $0.baseAddress, $0.count) }
    guard count > 0 else {
      throw DidNot(
        count == 0 ? "the server closed the connection" : "nothing to read in 5 s: errno \(errno)")
    }
    return Data(buffer.prefix(count))
  }

  func end() {
    close(descriptor)
  }
}
