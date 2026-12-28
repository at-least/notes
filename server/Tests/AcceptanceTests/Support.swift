import Foundation
import Logging
import NIOCore
import NIOPosix
import NotesHTTP
import NotesStore
import OneSQLite
import ServerTestSupport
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

/// Returns what `task` returned, or throws what it threw, and throws where the test was cancelled first, as at its time limit:
/// `task.value` itself is waited for past that, and a test that waited so would not end. `task` then goes on.
func theEnd<T: Sendable>(of task: Task<T, any Error>) async throws -> T {
  let (ends, end) = AsyncStream.makeStream(of: Void.self)
  let waiting = Task {
    _ = await task.result
    end.finish()
  }
  defer { waiting.cancel() }
  for await _ in ends {}
  try Task.checkCancellation()
  return try await task.value
}

/// Returns once a server's run that was asked to stop has ended, and throws what it ended with. It does not give the wait up
/// where the test was cancelled, as the server's folder is removed next: it cancels the run, which closes its connections.
private func theEndOfTheStopped(_ running: Task<Void, any Error>) async throws {
  try await withTaskCancellationHandler {
    try await running.value
  } onCancel: {
    running.cancel()
  }
}

/// A server over one database, on a port the system picked, until `stop`.
struct Served: Sendable {
  let client: Client
  let databasePath: String
  private let lines: KeptLines
  let listening: Listening
  /// Ends once `run` did, with the error `run` threw where it threw one.
  let running: Task<Void, any Error>

  init(
    client: Client, databasePath: String, lines: KeptLines, listening: Listening,
    running: Task<Void, any Error>
  ) {
    self.client = client
    self.databasePath = databasePath
    self.lines = lines
    self.listening = listening
    self.running = running
  }

  /// The lines the server and its framework logged since this was last asked, which no later call gives again. The first time, the start's own are among
  /// them: a test that reads a request's lines takes those before it sends it.
  func takeLoggedLines() -> [String] {
    lines.take()
  }

  /// Asks the server to stop and returns once its run has ended. Throws what the run ended with.
  func stop() async throws {
    await listening.stop()
    try await theEndOfTheStopped(running)
  }

  /// Runs `test` over this server and stops it once `test` returns or throws. An error that the run ended with fails the
  /// test: it is thrown where `test` returned, and recorded beside `test`'s own error where that threw one.
  func stopped<T>(after test: (Served) async throws -> T) async throws -> T {
    let value: T
    do {
      value = try await test(self)
    } catch {
      await stopRecordingItsError()
      throw error
    }
    try await stop()
    return value
  }

  /// Stops the server where another error is thrown already.
  fileprivate func stopRecordingItsError() async {
    do {
      try await stop()
    } catch {
      Issue.record(
        "stop() of the server, after the test threw an error of its own, ended in \(error), wanted its run to end with none"
      )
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

/// Serves `store` on a port the system picked, stamped by `now`, and waits until it listens. `epoch` is one made
/// for this start where none is given. The store stays its caller's to close, once this threw or the server is stopped.
func serve(
  store: Store, databasePath: String, lines: KeptLines, epoch: Epoch = .make(),
  now: @escaping @Sendable () -> Int64 = wallClock,
  on eventLoops: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton,
  bounds: ConnectionBounds = .served, signals: [UnixSignal] = []
) async throws -> Served {
  let log = lines.logger(from: .info)
  let server = Server(store: store, epoch: epoch, now: now, log: log)
  let (ports, bound) = AsyncStream.makeStream(of: Int.self)
  let listening = try await listen(
    server, host: "127.0.0.1", port: 0, on: eventLoops, bounds: bounds,
    // One logger for the server and for the framework, as the notes executable gives them
    logger: log, signals: signals
  ) { port in
    bound.yield(port)
  }
  let running = Task {
    defer { bound.finish() }
    try await listening.run()
  }
  // No port comes where the run ended before it listened, or where this task was cancelled
  for await port in ports where !Task.isCancelled {
    return Served(
      client: Client(
        baseURL: try #require(URL(string: "http://127.0.0.1:\(port)")), epoch: epoch.text),
      databasePath: databasePath, lines: lines, listening: listening, running: running)
  }
  await listening.stop()
  try await theEndOfTheStopped(running)
  try Task.checkCancellation()
  throw DidNot("the server's run ended before it listened, with no error")
}

/// Runs `test` over a server on a new database. Once `test` returns or throws, the server is stopped and the database
/// removed.
func withServer(
  now: @escaping @Sendable () -> Int64 = wallClock,
  on eventLoops: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton,
  bounds: ConnectionBounds = .served, _ test: (Served) async throws -> Void
) async throws {
  try await withTemporaryFolder { folder in
    try await withServer(
      newDatabase: folder.appendingPathComponent("notes.db").path, now: now, on: eventLoops,
      bounds: bounds, test)
  }
}

/// Runs `test` over a server on a new database, made at `path`, where no file is, as `withServer` below does on one that is
/// there.
func withServer<T: Sendable>(
  newDatabase path: String, epoch: Epoch = .make(),
  now: @escaping @Sendable () -> Int64 = wallClock,
  on eventLoops: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton,
  bounds: ConnectionBounds = .served, signals: [UnixSignal] = [],
  _ test: (Served) async throws -> T
) async throws -> T {
  try await makeNewDatabase(at: path, log: silentLog)
  return try await withServer(
    database: path, epoch: epoch, now: now, on: eventLoops, bounds: bounds, signals: signals, test)
}

/// Runs `test` over a server on the database at `path`, started for it under `epoch` (one made for this start
/// where none is given) and stopped once `test` returns or throws.
func withServer<T: Sendable>(
  database path: String, epoch: Epoch = .make(), now: @escaping @Sendable () -> Int64 = wallClock,
  on eventLoops: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton,
  bounds: ConnectionBounds = .served, signals: [UnixSignal] = [],
  _ test: (Served) async throws -> T
) async throws -> T {
  let lines = KeptLines()
  return try await withStore(path: path, newOneBy: newOneByCommand, log: lines.logger(from: .info))
  { store in
    let served = try await serve(
      store: store, databasePath: path, lines: lines, epoch: epoch, now: now,
      on: eventLoops, bounds: bounds, signals: signals)
    return try await served.stopped(after: test)
  }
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

  /// The versions a put that landed answered with.
  func versions() throws -> Versions {
    try #require(
      status == 200 ? decoded(VersionsAnswer.self)?.versions : nil,
      "a put that is to land: \(status) \(text)")
  }

  /// The keyring a GET of it answered with, nil before the first setup.
  func keyring() throws -> KeyringRow? {
    try keyringAnswer().keyring
  }

  /// The epoch a GET of the keyring answered with: that of a put which acts on this answer.
  func epoch() throws -> String {
    try keyringAnswer().epoch
  }

  private func keyringAnswer() throws -> KeyringAnswer {
    try #require(
      status == 200 ? decoded(KeyringAnswer.self) : nil, "the keyring: \(status) \(text)")
  }

  /// Whether `key` is in the body's object, whatever its value.
  func holds(key: String) -> Bool {
    (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?.keys.contains(key) ?? false
  }
}

private struct Refusal: Decodable {
  var error: String
}

/// A version as the wire has it: numbers by epoch.
typealias Versions = [String: Int64]

private struct VersionsAnswer: Decodable {
  var versions: Versions
}

struct ConflictAnswer: Decodable {
  var current: WireNote
}

/// The keyring's answer: `keyring` must be there, null or not.
private struct KeyringAnswer: Decodable {
  var epoch: String
  var keyring: KeyringRow?

  private enum CodingKeys: String, CodingKey {
    case epoch, keyring
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    epoch = try container.decode(String.self, forKey: .epoch)
    keyring = try container.decode(KeyringRow?.self, forKey: .keyring)
  }
}

struct ChangesAnswer: Decodable {
  var epoch: String
  var notes: [WireNote]
  var next: Int64
  var more: Bool
}

/// A note row as the app reads it off the wire: `blob` must be there, null or not, as the app's own decoder
/// insists (NotesAPI's `NoteRow` throws on a row without the key).
struct WireNote: Decodable, Equatable {
  var id: String
  var versions: Versions
  var deleted: Bool
  var blob: Data?
  var updatedAt: Int64

  private enum CodingKeys: String, CodingKey {
    case id, versions, deleted, blob
    case updatedAt = "updated_at"
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    versions = try container.decode(Versions.self, forKey: .versions)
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
  /// The epoch its puts are sent with: that of the start it was made for, as a sender that has read the keyring since has it.
  let epoch: String
  private let session = URLSession(configuration: Self.withNoTimeout)

  /// A request waits for its answer until its test is cancelled. URLSession cannot be told so: a day is past the end of any
  /// run of the tests, and where it is told nothing it gives up after a minute.
  private static var withNoTimeout: URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 86_400
    return configuration
  }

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

  /// Sends `target` byte for byte as it is given, on a connection of its own, and reads all that comes back.
  func sendRaw(_ method: String, _ target: String) async throws -> Answer {
    try await sendRaw(
      Data("\(method) \(target) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8))
  }

  /// Sends `request`, which is to make the server close the connection, and reads all that comes back.
  func sendRaw(_ request: Data) async throws -> Answer {
    let connection = try RawConnection(host: "127.0.0.1", port: try #require(baseURL.port))
    defer { connection.end() }
    try await connection.send(request)
    return try await connection.readToTheClose()
  }

  func putNote(id: String, base: Versions, sameAsBase: Bool = false, blob: Data) async throws
    -> Answer
  {
    try await send(
      "PUT", "/v1/notes/\(id)",
      body: noteBody(
        epoch: epoch, base: base, sameAsBase: sameAsBase, deleted: false, blob: blob))
  }

  func deleteNote(id: String, base: Versions) async throws -> Answer {
    try await send(
      "PUT", "/v1/notes/\(id)", body: noteBody(epoch: epoch, base: base, deleted: true, blob: nil))
  }

  func keyring() async throws -> Answer {
    try await send("GET", "/v1/keyring")
  }

  func putKeyring(base: Int64, blob: Data) async throws -> Answer {
    try await send(
      "PUT", "/v1/keyring", body: try keyringBody(epoch: epoch, base: base, blob: blob))
  }

  func changes(since: Int64) async throws -> Answer {
    try await send("GET", "/v1/changes?since=\(since)")
  }
}

/// Statements on the served database from outside the server, through a connection of the test's own.
func statements(_ served: Served, _ sql: [String]) async throws {
  try await statements(onTheDatabaseAt: served.databasePath, sql)
}

/// The same on the database at `path`, a new one where it `isNew`.
func statements(onTheDatabaseAt path: String, isNew: Bool = false, _ sql: [String]) async throws {
  let db = try SQLiteDatabase(path: path, file: isNew ? .mustBeNew : .mustExist)
  do {
    try await db.write { tx in
      for statement in sql {
        try tx.execute(SQL(trusted: statement))
      }
    }
    await closeAndSeeItClosed(db)
  } catch {
    await closeAndSeeItClosed(db)
    throw error
  }
}

/// Puts a note's row into the served database as it could stand there: `saveNumber` is the number of its last save.
func placeNote(
  _ served: Served, id: String, saveNumber: Int64, versions: Versions, deleted: Bool, blob: Data?
) async throws {
  let json = String(
    decoding: try JSONSerialization.data(withJSONObject: versions, options: .sortedKeys),
    as: UTF8.self)
  let db = try SQLiteDatabase(path: served.databasePath, file: .mustExist)
  do {
    try await db.write { tx in
      try tx.execute(
        """
        INSERT INTO notes (id, save_number, versions, seq, deleted, blob, updated_at)
          VALUES (\(id), \(saveNumber), \(json), 1, \(deleted), \(blob), 1)
        """)
    }
    await closeAndSeeItClosed(db)
  } catch {
    await closeAndSeeItClosed(db)
    throw error
  }
}

/// Puts living notes into the served database, their blobs of random bytes, `sizes` of them long. Their ids are
/// `noteID`'s of 0 and on, and they were changed in that order.
func placeNotes(_ served: Served, ofBytes sizes: [Int]) async throws {
  let db = try SQLiteDatabase(path: served.databasePath, file: .mustExist)
  do {
    try await db.write { tx in
      for (number, size) in sizes.enumerated() {
        try tx.execute(
          """
          INSERT INTO notes (id, save_number, versions, seq, deleted, blob, updated_at)
            VALUES (\(noteID(number)), 1, '{"e1":1}', \(number + 1), 0, randomblob(\(size)), 1)
          """)
      }
    }
    await closeAndSeeItClosed(db)
  } catch {
    await closeAndSeeItClosed(db)
    throw error
  }
}

/// Every value of every row of the served database, table by table: what a request that writes nothing leaves as it was.
func everyRow(of served: Served) async throws -> [String] {
  let db = try SQLiteDatabase(path: served.databasePath, file: .mustExist)
  do {
    let rows: [String] = try await db.read { tx in
      try tx.values(
        """
        SELECT 'note ' || quote(id) || quote(save_number) || quote(versions) || quote(seq) || quote(deleted)
            || quote(blob) || quote(updated_at) FROM notes
          UNION ALL SELECT 'revision ' || quote(note_id) || quote(save_number) || quote(deleted) || quote(blob)
            || quote(created_at) FROM revisions
          UNION ALL SELECT 'keyring ' || quote(version) || quote(blob) FROM keyring
          ORDER BY 1
        """)
    }
    await closeAndSeeItClosed(db)
    return rows
  } catch {
    await closeAndSeeItClosed(db)
    throw error
  }
}

/// Runs `test` while the tables the server answers from are away: every store call fails, as on a database that cannot be read.
/// They are back once it returns or throws, as a server that cannot ask them for their highest keys does not close its database.
func whileTheStoreIsBroken(_ served: Served, _ test: () async throws -> Void) async throws {
  let tables = ["notes", "revisions", "keyring"]
  try await statements(served, tables.map { "ALTER TABLE \($0) RENAME TO \($0)_away" })
  let tested: Result<Void, any Error>
  do { tested = .success(try await test()) } catch { tested = .failure(error) }
  try await statements(served, tables.map { "ALTER TABLE \($0)_away RENAME TO \($0)" })
  try tested.get()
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

/// Runs `test` while another connection holds the served database's writer: a write the server makes meanwhile waits for
/// it, for ten seconds at most (OneSQLite's wait for a lock). `test` begins once the holder is inside its write, and the
/// hold ends when `test` calls the function it is given, or returned or threw. Returns once the hold's connection is
/// closed.
func withTheWriterHeld(
  of served: Served, _ test: (_ endTheHold: @Sendable () -> Void) async throws -> Void
) async throws {
  let holder = try SQLiteDatabase(path: served.databasePath, file: .mustExist)
  let (holds, hold) = AsyncStream.makeStream(of: Void.self)
  // A write's body is synchronous, on the holder's own thread, so a semaphore is what it can wait for
  let end = DispatchSemaphore(value: 0)
  let held = Task {
    defer { hold.finish() }
    try await holder.write { _ in
      hold.yield()
      end.wait()
    }
  }
  do {
    // None comes where the write threw before it had the writer, which is thrown below
    for await _ in holds {
      defer { end.signal() }
      try await test { end.signal() }
      break
    }
    // Where this task was cancelled first, no `test` ran, and the holder is still to have the writer
    end.signal()
    try await held.value
    try Task.checkCancellation()
  } catch {
    await closeAndSeeItClosed(holder)
    throw error
  }
  await closeAndSeeItClosed(holder)
}

/// The puts of notes that have reached a server given this one's `clock`: it reads its clock once for each, when the
/// whole request is read and right before it asks for the write.
struct PutsReached: Sendable {
  let clock: @Sendable () -> Int64
  private let puts: AsyncStream<Void>

  init() {
    let (puts, put) = AsyncStream.makeStream(of: Void.self)
    self.puts = puts
    clock = {
      put.yield()
      return wallClock()
    }
  }

  /// Returns once `count` more puts have reached the server. Where the test is cancelled first, as at its time limit, it
  /// records how many did: what is thrown by then is shown nowhere.
  func wait(for count: Int) async throws {
    for reached in 0..<count {
      guard await puts.first(where: { _ in true }) != nil else {
        Issue.record("\(count) puts of notes were to reach the server, and \(reached) did")
        throw CancellationError()
      }
    }
  }
}

/// Runs `test` with an event loop of its own, ended once `test` returned or threw: a server on it reads its connections
/// one after the other, and shares it with no server of another test.
func withOneEventLoop(_ test: (any EventLoopGroup) async throws -> Void) async throws {
  let loop = MultiThreadedEventLoopGroup(numberOfThreads: 1)
  do {
    try await test(loop)
  } catch {
    do {
      try await loop.shutdownGracefully()
    } catch let ending {
      Issue.record(
        "shutdownGracefully() of the event loop, after the test threw an error of its own, ended in \(ending), wanted no error"
      )
    }
    throw error
  }
  try await loop.shutdownGracefully()
}

/// Returns once the server, one of `withOneEventLoop`'s, has read what was sent to it before on any connection, a close
/// too: a client is not told so. The loop that has answered a later connection has read what had come on the others. Where
/// the test is cancelled first, as at its time limit, it records that no answer came.
func waitUntilTheServerHasReadWhatWasSent(_ served: Served) async throws {
  do {
    try #require(try await served.client.sendRaw("GET", "/healthz").status == 200)
  } catch {
    if Task.isCancelled {
      Issue.record(
        "the server was to answer GET /healthz, once it has read what was sent before, and did not")
    }
    throw error
  }
}

/// A note's PUT's body with every field of it.
func noteBody(
  epoch: String, base: Versions, sameAsBase: Bool = false, deleted: Bool, blob: Data?
) throws -> Data {
  let blobJSON: Any = blob.map { $0.base64EncodedString() } ?? NSNull()
  return try JSONSerialization.data(withJSONObject: [
    "epoch": epoch, "base": base, "same_as_base": sameAsBase, "deleted": deleted,
    "blob": blobJSON,
  ])
}

func keyringBody(epoch: String, base: Int64, blob: Data?) throws -> Data {
  let blobJSON: Any = blob.map { $0.base64EncodedString() } ?? NSNull()
  return try JSONSerialization.data(withJSONObject: [
    "epoch": epoch, "base_version": base, "blob": blobJSON,
  ])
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

/// Runs a call that blocks. On a thread of Swift's pool it would hold what the server under test, in this process, needs
/// to answer it, and tests that run side by side hold them all.
private func onAThreadOfItsOwn<Answer: Sendable>(_ call: @escaping @Sendable () -> Answer) async
  -> Answer
{
  await withCheckedContinuation { continuation in
    Thread.detachNewThread { continuation.resume(returning: call()) }
  }
}

/// One TCP connection of the test's own, for what URLSession keeps to itself: whether the server
/// kept it, a request no URL can say, and the bytes after a head.
///
/// A read or a write waits for the server for as long as it takes: how long the server may take is said by a test of that
/// alone. One that still waits when its test is cancelled, as at the test's time limit, ends then, its thread too, and the
/// connection can be used no more.
///
/// Each pointer is into an address, a socket option or a byte buffer that outlives the call it is given to, and
/// never leaves it.
struct RawConnection: Sendable {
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
    #if canImport(Darwin)
      // A write to a connection that the server closed is then an error of the write. Without it the signal ends the
      // process on macOS; on Linux NIO has the whole process ignore it.
      var on: Int32 = 1
      let silent = unsafe setsockopt(
        descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
      guard silent == 0 else {
        close(descriptor)
        throw DidNot("setsockopt, which has a write to a closed connection fail: errno \(errno)")
      }
    #endif
  }

  /// Runs a call that blocks on the connection. The shutdown has it return: a close would not, and would leave the
  /// descriptor's number to another connection while the call still uses it.
  private func untilCancelled<Answer: Sendable>(
    _ call: @escaping @Sendable (_ descriptor: Int32) -> Answer
  ) async throws -> Answer {
    let answer = await withTaskCancellationHandler {
      await onAThreadOfItsOwn { [descriptor] in call(descriptor) }
    } onCancel: {
      // It fails only where the connection is no more, on which nothing waits
      _ = shutdown(descriptor, Int32(SHUT_RDWR))
    }
    try Task.checkCancellation()
    return answer
  }

  func send(_ bytes: Data) async throws {
    let unsent = try await untilCancelled { descriptor -> Unsent? in
      unsafe bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Unsent? in
        var sent = 0
        while sent < buffer.count {
          guard let base = buffer.baseAddress else { return nil }
          let written = unsafe write(descriptor, base + sent, buffer.count - sent)
          guard written > 0 else { return Unsent(bytes: buffer.count - sent, error: errno) }
          sent += written
        }
        return nil
      }
    }
    if let unsent {
      throw DidNot("\(unsent.bytes) bytes were not written: errno \(unsent.error)")
    }
  }

  private struct Unsent {
    let bytes: Int
    let error: Int32
  }

  /// Reads one response: its head, then as many body bytes as `Content-Length` names.
  func readResponse() async throws -> Answer {
    var received = Data()
    let headEnd = Data("\r\n\r\n".utf8)
    while received.range(of: headEnd) == nil {
      received += try await readSome()
    }
    let answer = try Self.answer(in: received)
    let length = Int(answer.headers["content-length"] ?? "") ?? 0
    var body = answer.body
    while body.count < length {
      body += try await readSome()
    }
    return Answer(
      status: answer.status, headers: answer.headers, body: Data(body.prefix(length)))
  }

  /// Reads one response until the server closes the connection: the body is all that came after the head, whatever
  /// `Content-Length` says.
  func readToTheClose() async throws -> Answer {
    try Self.answer(in: await waitForTheClose())
  }

  /// Returns once the server closed the connection, with all that came before.
  func waitForTheClose() async throws -> Data {
    var received = Data()
    while let some = try await readSomeOrTheClose() {
      received += some
    }
    return received
  }

  /// The response whose head `received` begins with, its body all that follows.
  private static func answer(in received: Data) throws -> Answer {
    let headEndRange = try #require(received.range(of: Data("\r\n\r\n".utf8)))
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
    let status = try #require(
      statusLine.split(separator: " ").dropFirst().first.flatMap { Int($0) })
    return Answer(
      status: status, headers: headers, body: Data(received[headEndRange.upperBound...]))
  }

  private func readSome() async throws -> Data {
    guard let some = try await readSomeOrTheClose() else {
      throw DidNot("the server closed the connection")
    }
    return some
  }

  /// What there is to read, or nil once the server closed the connection.
  func readSomeOrTheClose() async throws -> Data? {
    let (some, error) = try await untilCancelled { descriptor in
      var buffer = [UInt8](repeating: 0, count: 65_536)
      let count = buffer.withUnsafeMutableBytes {
        unsafe read(descriptor, $0.baseAddress, $0.count)
      }
      return count < 0 ? (Data?.none, errno) : (Data(buffer.prefix(count)), 0)
    }
    guard let some else { throw DidNot("read: errno \(error)") }
    return some.isEmpty ? nil : some
  }

  func end() {
    close(descriptor)
  }
}
