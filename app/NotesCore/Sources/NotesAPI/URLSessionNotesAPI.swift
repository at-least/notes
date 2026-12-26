public import Foundation
import NotesLog

public struct URLSessionNotesAPI: NotesAPI {
  private let baseURL: URL
  private let session: URLSession

  /// The most bytes that a request's body may have, which is the server's to say: `maxBodyBytes` in its Server.swift. The
  /// test `theMostBytesOfABodyAreTheServersNumber` reads that line and refuses another number here.
  public static let mostBytesOfABody = 4 << 20

  /// The most bytes that an answer's body may have. The largest right one holds one row, that of the largest put the server
  /// takes, and the row's base64 and versions are no longer in an answer than they were in the put's body. The 1 KiB is for what the answer writes that the put did not: the note's
  /// id, the number of the save itself, the edit time and the fields of a page, under 300 bytes. A page of more rows than
  /// one is far smaller, 1 MiB of blobs and versions at most (`mostBytesOfAPage` in the server's Store.swift).
  static let mostBytesOfAnAnswer = mostBytesOfABody + (1 << 10)

  /// The longest that nothing comes or goes: a hung connection holds the editor and every form that long, and the
  /// default of 60 s was too long (measured 2026-12-05). A body to send adds its own time (`secondsOnTheSlowestLine`).
  static let longestIdle: TimeInterval = 20

  /// The longest that a request takes with its answer, whatever trickles in meanwhile: the largest put and an answer as
  /// large take 25 minutes on the slowest line.
  static let longestRequest: TimeInterval = 30 * 60

  /// What `bytes` take on the slowest line served, 56 kbit/s, with a quarter added.
  static func secondsOnTheSlowestLine(_ bytes: Int) -> TimeInterval {
    Double(bytes) * 8 / 56_000 * 1.25
  }

  static let appSession = URLSession(
    configuration: configuration(longestIdle: longestIdle, longestRequest: longestRequest))

  static func configuration(longestIdle: TimeInterval, longestRequest: TimeInterval)
    -> URLSessionConfiguration
  {
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = longestIdle
    configuration.timeoutIntervalForResource = longestRequest
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    return configuration
  }

  public init(baseURL: URL) {
    self.init(baseURL: baseURL, session: Self.appSession)
  }

  public init(baseURL: URL, session: URLSession) {
    self.baseURL = baseURL
    self.session = session
  }

  public func changes(since: Int) async throws -> ChangesResponse {
    let (status, body) = try await send(
      URLRequest(
        url: try url(path: "v1/changes", query: [URLQueryItem(name: "since", value: String(since))])
      ))
    guard status == 200 else {
      throw httpError(status)
    }
    return try decode(ChangesResponse.self, from: body)
  }

  public func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    var request = URLRequest(url: try url(path: "v1/notes/\(id)"))
    request.httpMethod = "PUT"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(
      PutNoteBody(base: base, isSameAsBase: sameAsBase, content: content, epoch: epoch))
    let (status, body) = try await send(request)
    switch status {
    case 200:
      return .applied(try decode(SavedResponse.self, from: body).versions)
    case 409:
      return .conflict(current: try decode(ConflictResponse.self, from: body).current)
    case 412:
      return .otherEpoch
    default:
      throw httpError(status)
    }
  }

  public func keyring() async throws -> KeyringRead {
    let (status, body) = try await send(URLRequest(url: try url(path: "v1/keyring")))
    switch status {
    case 200:
      return try decode(KeyringAnswer.self, from: body).read
    default:
      throw httpError(status)
    }
  }

  public func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
    -> PutKeyringOutcome
  {
    var request = URLRequest(url: try url(path: "v1/keyring"))
    request.httpMethod = "PUT"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(
      PutKeyringBody(baseVersion: baseVersion, blob: blob, epoch: epoch))
    let (status, _) = try await send(request)
    switch status {
    case 200:
      return .applied
    case 409:
      return .conflict
    case 412:
      return .otherEpoch
    default:
      throw httpError(status)
    }
  }

  private func url(path: String, query: [URLQueryItem]? = nil) throws -> URL {
    var components = URLComponents(
      url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
    components?.queryItems = query
    guard let url = components?.url else {
      throw NotesAPIError.badResponse
    }
    return url
  }

  private func send(_ request: URLRequest) async throws(NotesAPIError) -> (status: Int, body: Data)
  {
    var request = request
    // The system takes a body in pieces of up to 2 MiB, and while one goes out over a slow line the session sees nothing go
    // (measured 2026-12-25 on the mini)
    request.timeoutInterval =
      session.configuration.timeoutIntervalForRequest
      + Self.secondsOnTheSlowestLine(request.httpBody?.count ?? 0)
    let task = session.dataTask(with: request)
    let (chunks, coming) = AsyncThrowingStream<Data, any Error>.makeStream()
    // Of a caller that was cancelled, and of a body whose reading was stopped, too
    coming.onTermination = { _ in task.cancel() }
    task.delegate = AnswerDelegate(coming)
    task.resume()
    var body = Data()
    do {
      for try await chunk in chunks {
        let came = body.count + chunk.count
        guard came <= Self.mostBytesOfAnAnswer else {
          throw NotesAPIError.refusedAnswer(.tooLarge(most: Self.mostBytesOfAnAnswer, came: came))
        }
        body.append(chunk)
        task.resume()
      }
    } catch let refused as NotesAPIError {
      throw refused
    } catch let error as URLError {
      throw Self.error(of: error.code)
    } catch {
      throw .badResponse
    }
    // The chunks end early for a caller that was cancelled, as they do after the last
    if Task.isCancelled { throw .cancelled }
    guard let http = task.response as? HTTPURLResponse else { throw .badResponse }
    return (http.statusCode, body)
  }

  private static func error(of code: URLError.Code) -> NotesAPIError {
    switch code {
    case .cancelled: .cancelled
    case _ where connectionLostCodes.contains(code): .network
    case _ where untrustedServerCodes.contains(code): .untrustedServer(code: code.rawValue)
    default: .badResponse
    }
  }

  /// The codes that mean that the device is offline, or that the connection broke, while it was being secured too
  /// (`secureConnectionFailed`, which says nothing of a certificate).
  private static let connectionLostCodes: Set<URLError.Code> = [
    .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
    .notConnectedToInternet, .networkConnectionLost, .secureConnectionFailed,
    .dataNotAllowed, .internationalRoamingOff, .callIsActive,
  ]

  /// The codes that mean that the certificate shown is not one to trust. `clientCertificateRejected` and
  /// `clientCertificateRequired` are of a certificate of the app's, which has none.
  private static let untrustedServerCodes: Set<URLError.Code> = [
    .serverCertificateHasBadDate, .serverCertificateUntrusted,
    .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
  ]

  private func httpError(_ status: Int) -> NotesAPIError {
    switch status {
    case 400: return .badRequest
    case 404: return .otherForm
    case 413: return .tooLarge
    case 500...599: return .serverError(status)
    default: return .badResponse
    }
  }

  private func decode<T: Decodable>(_ type: T.Type, from body: Data) throws -> T {
    do {
      return try JSONDecoder().decode(type, from: WireForm.asciiAlone(body))
    } catch let refused as RefusedAnswer {
      throw NotesAPIError.refusedAnswer(refused)
    } catch {
      throw NotesAPIError.badResponse
    }
  }
}

/// Hands the body of one answer on as it comes. The task is held after each piece until its reader has taken it and resumes
/// the task, so what waits to be read does not grow with the body.
private final class AnswerDelegate: NSObject, URLSessionDataDelegate {
  private let coming: AsyncThrowingStream<Data, any Error>.Continuation

  init(_ coming: AsyncThrowingStream<Data, any Error>.Continuation) {
    self.coming = coming
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    dataTask.suspend()
    coming.yield(data)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    coming.finish(throwing: error)
  }
}

/// A note put's body, whose hand-written encode sends `blob` as a literal null, which the server's contract
/// requires: the synthesized one omits the key.
struct PutNoteBody: Encodable, NotShown {
  let base: SavedVersions
  let isSameAsBase: Bool
  let isDeleted: Bool
  let blob: Data?
  let epoch: String

  init(base: SavedVersions, isSameAsBase: Bool, content: NoteContent, epoch: String) {
    self.epoch = epoch
    self.base = base
    self.isSameAsBase = isSameAsBase
    switch content {
    case .live(let blob):
      isDeleted = false
      self.blob = blob
    case .deleted:
      isDeleted = true
      self.blob = nil
    }
  }

  enum CodingKeys: String, CodingKey {
    case base, deleted, epoch
    case sameAsBase = "same_as_base"
    case blob
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(base, forKey: .base)
    try container.encode(isSameAsBase, forKey: .sameAsBase)
    try container.encode(isDeleted, forKey: .deleted)
    try container.encode(blob, forKey: .blob)
    try container.encode(epoch, forKey: .epoch)
  }
}

struct PutKeyringBody: Encodable, NotShown {
  let baseVersion: Int
  let blob: Data
  let epoch: String

  enum CodingKeys: String, CodingKey {
    case baseVersion = "base_version"
    case blob, epoch
  }
}

private struct ConflictResponse: Decodable {
  let current: NoteRow
}

private struct SavedResponse: Decodable {
  let versions: SavedVersions

  enum CodingKeys: String, CodingKey {
    case versions
  }

  init(from decoder: any Decoder) throws {
    versions = try decoder.container(keyedBy: CodingKeys.self).decodeOfASave(forKey: .versions)
  }
}

/// The start that answers, and the keyring, or null before the first setup. Both fields are always there: an answer
/// without `keyring` says nothing of one, and read as "none" it would have this device set a password up. An epoch of
/// another form is refused here, as every put with it would be a 400, which is said of each note.
private struct KeyringAnswer: Decodable {
  let read: KeyringRead

  enum CodingKeys: String, CodingKey {
    case epoch, keyring
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let epoch = try container.decodeEpoch(forKey: .epoch)
    // The synthesized decoder reads a field that is missing as null
    let keyring = try container.decode(KeyringResponse?.self, forKey: .keyring)
    read = KeyringRead(epoch: epoch, keyring: keyring.map(KeyringState.present) ?? .absent)
  }
}
