import Foundation
import HTTPTypes
import HummingbirdCore
public import Logging
public import NIOCore
public import NotesStore
import ServiceLifecycle
public import UnixSignals

/// A request body larger than this is refused.
public let maxBodyBytes = 4 << 20

/// The wall clock in unix ms: what the server stamps every write with when it is given no other clock.
public func wallClock() -> Int64 {
  Int64(Date().timeIntervalSince1970 * 1000)
}

/// What one request's handler answers: its status and body, and for a refusal the reason its log line gives.
private struct Reply {
  var status: HTTPResponse.Status
  var body = ByteBuffer()
  var contentType = "application/json"
  /// The methods a 405 names in `Allow`.
  var allow: String?
  var reason: String?

  static func json(_ status: HTTPResponse.Status, _ value: some Encodable, reason: String? = nil)
    -> Reply
  {
    var reply = Reply(status: status)
    let json = Self.encoded(value)
    // Of its whole size from the start, so that the one copy the framework asks for is the only one
    reply.body = ByteBufferAllocator().buffer(capacity: json.count + 1)
    reply.body.writeBytes(json)
    reply.body.writeInteger(UInt8(ascii: "\n"))
    reply.reason = reason
    return reply
  }

  /// One line of JSON, no slash escaped: the app's decoders read base64 in it.
  private static func encoded(_ value: some Encodable) -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    // Every answer is a struct of Data, strings and numbers, which JSON holds
    do {
      return try encoder.encode(value)
    } catch {
      fatalError("an answer of \(type(of: value)) did not encode as JSON: \(error)")
    }
  }

  static func text(_ status: HTTPResponse.Status, _ text: String) -> Reply {
    var reply = Reply(status: status)
    reply.body = ByteBuffer(string: text)
    reply.contentType = "text/plain; charset=utf-8"
    return reply
  }

  /// `reason` is the log line's, where the line says part of `message` already.
  static func refused(
    _ status: HTTPResponse.Status, _ message: String, reason: String? = nil
  ) -> Reply {
    json(status, Refusal(error: message), reason: reason ?? message)
  }

  var response: Response {
    var fields = HTTPFields()
    fields[.contentType] = contentType
    if let allow {
      fields[.allow] = allow
    }
    return Response(status: status, headers: fields, body: ResponseBody(byteBuffer: body))
  }
}

private struct Refusal: Encodable {
  var error: String
}

/// A reply that refuses a request: what the body's reader answers instead of a body.
private struct Refused: Error {
  var reply: Reply
}

private struct VersionsAnswer: Encodable {
  var versions: SavedVersions
}

private struct ConflictAnswer: Encodable {
  var current: NoteRow
}

/// `keyring` is null under its key before the first setup.
private struct KeyringAnswer: Encodable {
  var epoch: Epoch
  var keyring: KeyringRow?

  private enum CodingKeys: String, CodingKey {
    case epoch, keyring
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(epoch, forKey: .epoch)
    try container.encode(keyring, forKey: .keyring)
  }
}

private struct Empty: Encodable {}

private struct ChangesAnswer: Encodable {
  var epoch: Epoch
  var notes: [NoteRow]
  var next: Int64
  var more: Bool
}

/// The body of a PUT, which says what its `blob` takes: that of the one is not that of the other.
private protocol PutBody: Decodable {
  static var blobWanted: String { get }
}

/// The body of a note's PUT. Every field is required: a missing one is no create.
private struct NotePutBody: PutBody {
  static let blobWanted = "standard base64, or null for a deleted note"

  /// That of the keyring answer the sender acted on, as in the keyring's own put.
  var epoch: Epoch
  var base: SavedVersions
  var sameAsBase: Bool
  var deleted: Bool
  var blob: Data?

  private enum CodingKeys: String, CodingKey {
    case epoch, base, deleted, blob
    case sameAsBase = "same_as_base"
  }

  /// `blob` may be null and may not be missing, which the synthesized one takes for null.
  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    epoch = try container.decode(Epoch.self, forKey: .epoch)
    base = try container.decode(SavedVersions.self, forKey: .base)
    sameAsBase = try container.decode(Bool.self, forKey: .sameAsBase)
    deleted = try container.decode(Bool.self, forKey: .deleted)
    blob = try container.decode(Data?.self, forKey: .blob)
  }
}

private struct KeyringPutBody: PutBody {
  static let blobWanted = "standard base64 and not empty"

  var epoch: Epoch
  var baseVersion: Int64
  var blob: Data?

  private enum CodingKeys: String, CodingKey {
    case epoch
    case baseVersion = "base_version"
    case blob
  }
}

/// Why a PUT's body is refused before it is decoded, or nil where it is not: it holds more than ASCII. To decode it Swift
/// hashes the names in it, and brings each to one Unicode form for that, which takes the square of the length of a run of
/// combining marks that are not in their order: minutes for one name in a body of the size that is taken (PLAN.md,
/// Assumptions). A body with bytes of 0 is one that Foundation takes for UTF-16, whose marks may have no byte past 0x7F.
private func refusalOfMoreThanASCII(in body: ByteBufferView) -> String? {
  var isAfterBackslash = false
  for (offset, byte) in body.enumerated() {
    let found: String
    if !(0x01...0x7F).contains(byte) {
      let hex = String(byte, radix: 16, uppercase: true)
      found = "the byte at offset \(offset) is 0x\(hex.count == 1 ? "0" : "")\(hex)"
    } else if isAfterBackslash && byte == UInt8(ascii: "u") {
      found = #"a \u escape is at offset \#(offset - 1)"#
    } else {
      // The second of two backslashes is an escaped one and escapes nothing itself
      isAfterBackslash = !isAfterBackslash && byte == UInt8(ascii: "\\")
      continue
    }
    return
      #"the body must be ASCII, each byte from 0x01 to 0x7F, with no character written as a \u escape, and "#
      + found
  }
  return nil
}

/// Why a PUT's body did not decode as `type`, in the names its sender wrote.
private func refusal(of error: any Error, decoding type: any PutBody.Type) -> String {
  switch error {
  case DecodingError.keyNotFound(let key, _):
    return "\(key.stringValue) is required"
  case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context),
    DecodingError.dataCorrupted(let context):
    switch context.codingPath.first?.stringValue {
    case "epoch":
      return "epoch must be the one GET /v1/keyring answered, 1 to 32 characters of a-z and 0-9"
    case "base":
      return
        "base must be an object of epochs, each 1 to 32 characters of a-z and 0-9, and numbers from 1, "
        + "or {} for a note never uploaded"
    case let field? where ["same_as_base", "deleted"].contains(field):
      return "\(field) must be true or false"
    case "blob":
      return "blob must be \(type.blobWanted)"
    case "base_version":
      return "base_version must be an integer >= 0"
    default:
      return notTheJSONWanted
    }
  default:
    return notTheJSONWanted
  }
}

/// The decoder names no field for these: a body that is no JSON or no object, and a number that does not fit.
private let notTheJSONWanted =
  "bad JSON body: it must be a JSON object, and each number in it an integer that 64 bits hold"

/// Why a note's put was refused with the row: the epochs of the row that `base` is behind in, four at most and then how
/// many more, as nothing bounds how many a row holds. What else `base` holds is its sender's text and stays out of the
/// log.
private func conflictReason(_ base: SavedVersions, _ row: SavedVersions) -> String {
  let behind = base.epochsBehind(row)
  let named = behind.prefix(4)
  let names = named.map { epoch, own, other in
    "\(epoch) (\(own.map(String.init) ?? "none"), the row \(other))"
  }
  let more = behind.count - named.count
  return "base is behind the row in " + names.joined(separator: ", ")
    + (more > 0 ? " and \(more) more" : "")
}

/// The server's whole API over one database: the routes, their answers, and one log line per request. It never logs
/// a body: bodies hold blobs.
public struct Server: Sendable {
  private let store: Store
  private let epoch: Epoch
  private let now: @Sendable () -> Int64
  private let log: Logger

  /// `epoch` is one of this start's own: what is saved from now on is numbered under it. `now` is the clock every
  /// `updated_at` and `created_at` is stamped by, in unix ms.
  public init(
    store: Store, epoch: Epoch, now: @escaping @Sendable () -> Int64, log: Logger
  ) {
    self.store = store
    self.epoch = epoch
    self.now = now
    self.log = log
  }

  func answer(_ request: Request, from peer: String) async -> Response {
    // caddy is the client of the loopback listener and sends the app's address itself
    var from = peer
    if let name = HTTPField.Name("X-Forwarded-For"),
      let forwarded = request.headers[name], !forwarded.isEmpty
    {
      from = forwarded
    }
    let started = ContinuousClock.now
    let reply = await reply(to: request)
    let took = Int((ContinuousClock.now - started) / .milliseconds(1))
    let reason = reply.reason.map { ": " + $0 } ?? ""
    log.info(
      "\(request.method.rawValue) \(cut(request.uri.path)) \(reply.status.code) \(took)ms from \(from)\(reason)"
    )
    return reply.response
  }

  private func reply(to request: Request) async -> Reply {
    // A HEAD is answered as the GET beside it, without the body.
    let method: HTTPRequest.Method = request.method == .head ? .get : request.method
    let path = request.uri.path
    switch (method, path) {
    case (.get, "/healthz"):
      return await health()
    case (.get, "/v1/changes"):
      return await changes(request)
    case (.get, "/v1/keyring"):
      return await keyring()
    case (.put, "/v1/keyring"):
      return await putKeyring(request)
    case (.put, _):
      if let id = Server.noteID(in: path) {
        return await putNote(id, request)
      }
      return unrouted(request.method, path)
    default:
      return unrouted(request.method, path)
    }
  }

  /// The methods `path` answers, or nil where the API has no such path.
  private static func methods(of path: String) -> [HTTPRequest.Method]? {
    switch path {
    case "/healthz", "/v1/changes": [.get]
    case "/v1/keyring": [.get, .put]
    default: noteID(in: path) == nil ? nil : [.put]
    }
  }

  /// The id in a note's path, `/v1/notes/<id>`: nil for any other path.
  private static func noteID(in path: String) -> String? {
    guard path.hasPrefix("/v1/notes/") else { return nil }
    let id = path.dropFirst("/v1/notes/".count)
    return id.isEmpty || id.contains("/") ? nil : String(id)
  }

  /// The refusal of a request that no route answers, for its path or for its method there. The log line has the method
  /// and the path before the reason, so the reason does not say them again.
  private func unrouted(_ method: HTTPRequest.Method, _ path: String) -> Reply {
    let asked = "\(method.rawValue) \(cut(path)) was asked for"
    guard let methods = Server.methods(of: path) else {
      return .refused(
        .notFound, "\(asked), and this server has no such path", reason: "no such path")
    }
    let taken = methods.map(\.rawValue).joined(separator: ", ")
    var reply = Reply.refused(
      .methodNotAllowed, "\(asked), and this path takes \(taken)", reason: "takes \(taken)")
    reply.allow = taken
    return reply
  }

  /// Whoever watches it learns of lost files before a device does. It reads no row: of a damaged file it knows what a read or a
  /// write has met before.
  private func health() async -> Reply {
    do {
      try await store.lookAtItsFiles()
    } catch {
      return storeFailed("look at the database's files", error)
    }
    return .text(.ok, "ok\n")
  }

  private func changes(_ request: Request) async -> Reply {
    guard let sent = sentSince(in: request.uri) else {
      return .refused(.badRequest, "since is required")
    }
    guard let since = nonNegative(sent) else {
      return .refused(
        .badRequest,
        "since must be from 0 to \(Int64.max), in the digits 0-9 alone, and "
          + "\(sent.isEmpty ? "nothing" : cut(sent)) was sent")
    }
    let page: ChangesPage
    do {
      page = try await store.changes(since: since)
    } catch {
      return storeFailed("read changes", error)
    }
    return .json(
      .ok, ChangesAnswer(epoch: epoch, notes: page.notes, next: page.next, more: page.more))
  }

  private func putNote(_ id: String, _ request: Request) async -> Reply {
    guard isLowercaseUUID(id) else {
      return .refused(.badRequest, "id must be a lowercase UUID")
    }
    let put: NotePutBody
    switch await body(of: request, as: NotePutBody.self) {
    case .success(let body): put = body
    case .failure(let refusal): return refusal.reply
    }
    let content: NoteContent
    switch (put.deleted, put.blob) {
    case (false, let blob?): content = .living(blob)
    case (true, nil): content = .deleted
    default: return .refused(.badRequest, "blob must be null exactly when deleted is true")
    }
    let result: WriteResult<SavedVersions, NoteRow>
    do {
      result = try await store.putNote(
        id: id, base: put.base, sameAsBase: put.sameAsBase, content: content, actedOn: put.epoch,
        epoch: epoch, now: now())
    } catch StoreError.emptyBlob {
      return .refused(.badRequest, "blob must not be empty")
    } catch StoreError.nothingToPutBack {
      return .refused(
        .badRequest, "same_as_base must be false when base is {} or deleted is true")
    } catch StoreError.otherEpoch {
      return actedOnAnotherStart(put.epoch)
    } catch StoreError.noNextNumber {
      return .refused(.badRequest, "\(StoreError.noNextNumber)")
    } catch {
      return storeFailed("write note", error)
    }
    switch result {
    case .written(let versions):
      return .json(.ok, VersionsAnswer(versions: versions))
    case .conflict(let current):
      return .json(
        .conflict, ConflictAnswer(current: current),
        reason: conflictReason(put.base, current.versions))
    }
  }

  private func keyring() async -> Reply {
    let row: KeyringRow?
    do {
      row = try await store.keyring()
    } catch {
      return storeFailed("read keyring", error)
    }
    return .json(.ok, KeyringAnswer(epoch: epoch, keyring: row))
  }

  private func putKeyring(_ request: Request) async -> Reply {
    let put: KeyringPutBody
    switch await body(of: request, as: KeyringPutBody.self) {
    case .success(let body): put = body
    case .failure(let refusal): return refusal.reply
    }
    guard put.baseVersion >= 0 else {
      return .refused(.badRequest, "base_version must be >= 0")
    }
    let result: WriteResult<Int64, KeyringRow?>
    do {
      guard let blob = put.blob else { throw StoreError.emptyBlob }
      result = try await store.putKeyring(
        base: put.baseVersion, blob: blob, actedOn: put.epoch, epoch: epoch)
    } catch StoreError.emptyBlob {
      return .refused(.badRequest, "blob is required")
    } catch StoreError.otherEpoch {
      return actedOnAnotherStart(put.epoch)
    } catch {
      return storeFailed("write keyring", error)
    }
    switch result {
    case .written:
      return .json(.ok, Empty())
    case .conflict(nil):
      return .refused(.badRequest, "base_version must be 0 when no keyring exists")
    case .conflict(let current?):
      return .json(
        .conflict, Empty(),
        reason: "base_version \(put.baseVersion), stored \(current.version)")
    }
  }

  /// The refusal of a put whose sender looked at the server before it was started as this one. What it saw may have been
  /// another database, so nothing of this one is told but its epoch.
  private func actedOnAnotherStart(_ sent: Epoch) -> Reply {
    .refused(
      .preconditionFailed,
      "epoch \(sent) is another start's, and this one's is \(epoch): nothing was written. "
        + "GET /v1/keyring again: only where its keyring is still the one this put was made for, send the put again with "
        + "the epoch of that answer")
  }

  /// The request's body as `type`, or the refusal of one that is over the limit, unreadable, more than ASCII or not of that
  /// form.
  private func body<Body: PutBody>(of request: Request, as type: Body.Type) async
    -> Result<Body, Refused>
  {
    await read(request).flatMap { bytes in
      if let refusal = refusalOfMoreThanASCII(in: bytes) {
        return .failure(Refused(reply: .refused(.badRequest, refusal)))
      }
      return Result { try JSONDecoder().decode(type, from: Data(bytes)) }
        .mapError { Refused(reply: .refused(.badRequest, refusal(of: $0, decoding: type))) }
    }
  }

  /// The request's body, or the refusal of one over the limit or left unread. Reading stops at the first part
  /// past the limit; Hummingbird reads what is left of the body before the connection's next request.
  private func read(_ request: Request) async -> Result<ByteBufferView, Refused> {
    var iterator = request.body.makeAsyncIterator()
    var body = ByteBuffer()
    do {
      while let part = try await iterator.next() {
        guard body.readableBytes + part.readableBytes <= maxBodyBytes else {
          return .failure(Refused(reply: .refused(.contentTooLarge, "body over 4 MiB")))
        }
        var part = part
        body.writeBuffer(&part)
      }
    } catch {
      return .failure(
        Refused(reply: .refused(.badRequest, "the body could not be read to its end")))
    }
    return .success(body.readableBytesView)
  }

  private func storeFailed(_ operation: String, _ error: any Error) -> Reply {
    log.error("\(operation): \(String(describing: error))")
    return .refused(.internalServerError, operation)
  }
}

/// The text of the query's first `since`, as it was sent: not decoded, so that what is read and what a refusal names are
/// one text. Nil where the query has none.
private func sentSince(in uri: URI) -> Substring? {
  for parameter in (uri.query ?? "").split(separator: "&") {
    let parts = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
    if parts[0] == "since" { return parts.count == 2 ? parts[1] : "" }
  }
  return nil
}

/// A part of a request's target as an answer and a log line name it: whole up to 60 characters, which is more than any
/// path of the API has, and a longer one by its first 60 and its length. No line break and no other control character is
/// in it, as the HTTP parser takes a target of printable ASCII alone.
private func cut(_ part: some StringProtocol) -> String {
  let length = part.count
  return length <= 60 ? String(part) : "\(part.prefix(60))… (\(length) characters)"
}

/// The number `text` writes in the digits 0-9 alone: nil for anything else, a sign included, which `Int64` would take.
private func nonNegative(_ text: Substring) -> Int64? {
  text.utf8.allSatisfy { (48...57).contains($0) } ? Int64(text) : nil
}

/// `^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$`: the client makes every id lowercase.
private func isLowercaseUUID(_ id: String) -> Bool {
  let groups = id.split(separator: "-", omittingEmptySubsequences: false)
  guard groups.count == 5, [8, 4, 4, 4, 12] == groups.map(\.count) else { return false }
  return groups.allSatisfy { group in
    group.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}

/// A server that listens while `run` runs. The store it answers from stays open: whoever opened it closes it, once `run`
/// has ended.
public struct Listening: Sendable {
  private let group: ServiceGroup

  init(group: ServiceGroup) {
    self.group = group
  }

  /// Serves until `stop` or one of the signals. A connection on which no answer is owed is closed then, and one of an
  /// answer that its client has not taken whole yet, which is so cut; every other once it is answered, or at the stop's
  /// longest time. Returns, with no error in that case too, once all are closed.
  public func run() async throws {
    try await group.run()
  }

  /// Asks `run` to end and does not wait for it. Asked before `run` began, `run` ends as soon as it has.
  public func stop() async {
    await group.triggerGracefulShutdown()
  }
}

/// What bounds a server's connections and its stop.
public struct ConnectionBounds: Sendable {
  /// How long a connection is kept on which nothing comes while no answer is owed, and how long an answer may take to be
  /// taken whole. The second is counted from where the server has the answer ready, and what the client takes meanwhile
  /// does not start it anew: an answer still being taken by then is cut. It is not where a later request that came whole
  /// waits on the same connection: such a connection has no longest time but the stop's. A request whose body stopped
  /// half way leaves its line in the log.
  public let longestIdle: Duration

  /// How many connections are served at once. At that many, which the log says, no other is taken until one is closed: it
  /// waits in the system's queue. The system hands over up to four at a time, so there may be three more.
  public let most: Int

  /// How long a stop waits for the requests that are being read or answered. The connections still open then are closed,
  /// which the log says: nothing a client does or leaves undone holds a stop for longer.
  public let longestStop: Duration

  public init(longestIdle: Duration, most: Int, longestStop: Duration) {
    self.longestIdle = longestIdle
    self.most = most
    self.longestStop = longestStop
  }

  /// A served database's.
  /// - 15 minutes: the largest answer, one note of `maxBodyBytes`, is taken whole over a line of 56 kbit/s, the slowest
  ///   that is served, in 12 and a half, a quarter of its bytes added for the line's own (the headers of its packets, of
  ///   TLS and of the tunnel). What is left is over the 2 minutes for which caddy keeps the connection idle after that,
  ///   so caddy has given it up before the server closes it, and sends no request on one that is being closed.
  /// - 64: above the 32 idle connections that caddy keeps, and each may hold a body of `maxBodyBytes` in memory, several
  ///   times over while it is decoded.
  /// - 30 seconds: past the 10 for which a write waits for a lock that another process holds, so one such wait does not
  ///   keep a request from its answer. Writes run one at a time and each may wait so long, so several may: a save that
  ///   still waits by then is refused, and one that has the lock runs to its end, which the run waits for. Behind it come up
  ///   to three waits of 10 seconds each: of a call that SQLite itself has wait, of the reading before the close and of the close.
  ///   That reading opens the database a second time and asks both, and the first of its calls that waits to the end of
  ///   its 10 seconds ends it, with the database left open. So 30 of the 90 after which systemd kills a service that has not stopped are
  ///   left for its one read of every page: 803 MB took 2.2 seconds from an NVMe disk with none of it in the system's cache, and
  ///   0.2 with all, and the second open and its close 2 milliseconds together (2026-12-29).
  public static let served = ConnectionBounds(
    longestIdle: .seconds(900), most: 64, longestStop: .seconds(30))
}

/// The address and the port a server was to listen on could not be had.
struct CannotListen: Error, CustomStringConvertible {
  let host: String
  let port: Int
  let cause: any Error

  var description: String {
    "cannot listen on \(host):\(port): \(cause). `sudo ss -ltnp 'sport = :\(port)'` names the program that has the port, "
      + "where one has it, and `ip address` the addresses this machine has"
  }
}

/// The framework's server, which a stop that took its longest time cancels: it then closes its connections.
private struct BoundedByItsStop: Service {
  let server: any Service
  let host: String
  let port: Int
  let longestStop: Duration
  let log: Logger

  func run() async throws {
    do {
      try await server.run()
    } catch let error as IOError {
      // What fails once it listens it logs and does not throw
      throw CannotListen(host: host, port: port, cause: error)
    } catch let error as SocketAddressError.UnknownHost {
      throw CannotListen(host: host, port: port, cause: error)
    }
    if Task.isCancelled {
      log.warning(
        "the run was cancelled with requests unanswered, as a stop does after \(longestStop): their connections were closed"
      )
    }
  }
}

/// The framework asks this before it takes a connection.
private struct ConnectionsTaken: AvailableConnectionsDelegate {
  let most: Int
  let log: Logger
  var open = 0

  mutating func connectionOpened() {
    open += 1
    if open == most {
      log.warning(
        "open connections: \(most), the most there may be: another waits until one is closed")
    }
  }

  mutating func connectionClosed() { open -= 1 }

  func isAcceptingNewConnections() -> Bool { open < most }
}

/// A client's address as a request's log line has it.
private func named(_ address: SocketAddress?) -> String {
  guard let address, let ip = address.ipAddress, let port = address.port else {
    return "an address that is not known"
  }
  return "\(ip):\(port)"
}

/// Listens for the app's requests on `host:port` (0 for a port the system picks) and answers them from `server`.
/// `listening` is told the port once it is bound, and is not called where a stop closed the socket before the port was read:
/// the run then ends as after any other stop. The connections are read and written on `eventLoops`, in turn, which
/// stay their caller's to end.
public func listen(
  _ server: Server, host: String, port: Int, on eventLoops: any EventLoopGroup,
  bounds: ConnectionBounds, logger: Logger,
  signals: [UnixSignal] = [.sigterm, .sigint],
  listening: @escaping @Sendable (Int) async -> Void = { _ in }
) async throws -> Listening {
  let responder = try HTTPServerBuilder.http1(
    configuration: .init(idleTimeout: TimeAmount(bounds.longestIdle))
  ).buildServer(
    configuration: ServerConfiguration(
      address: .hostname(host, port: port),
      availableConnectionsDelegate: ConnectionsTaken(most: bounds.most, log: logger)),
    eventLoopGroup: eventLoops,
    logger: logger
  ) { request, responseWriter, channel in
    let response = await server.answer(request, from: named(channel.remoteAddress))
    try await responseWriter.write(response: response.head, body: response.body)
  } onServerRunning: { channel in
    guard let address = channel.localAddress else {
      // swift-nio takes the address from a channel that is closed, which a stop does as soon as the socket is bound
      guard !channel.isActive else {
        fatalError("the listening socket is open and its address is not known")
      }
      logger.info(
        "the listening socket was closed before its port was read, as by a stop that came while the server started: no port is told, as nobody can connect"
      )
      return
    }
    // What is bound to a host has a port, so there is no way on for a caller without one
    guard let port = address.port else {
      fatalError("the listening socket has no port: its address is \(address)")
    }
    await listening(port)
  }
  var configuration = ServiceGroupConfiguration(
    services: [
      BoundedByItsStop(
        server: responder, host: host, port: port, longestStop: bounds.longestStop, log: logger)
    ],
    gracefulShutdownSignals: signals, logger: logger)
  configuration.maximumGracefulShutdownDuration = bounds.longestStop
  return Listening(group: ServiceGroup(configuration: configuration))
}
