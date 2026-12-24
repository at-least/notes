public import Foundation

public struct URLSessionNotesAPI: NotesAPI {
  private let baseURL: URL
  private let session: URLSession

  /// The app's session, a request timing out at 20 s: the default 60 s held the editor and every form that long on a
  /// hung connection (measured 2026-12-05).
  static let appSession: URLSession = {
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 20
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    return URLSession(configuration: configuration)
  }()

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

  private func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
    let body: Data
    let response: URLResponse
    do {
      (body, response) = try await session.data(for: request)
    } catch let error as URLError {
      if error.code == .cancelled { throw NotesAPIError.cancelled }
      throw Self.connectionLostCodes.contains(error.code)
        ? NotesAPIError.network : NotesAPIError.badResponse
    } catch {
      throw NotesAPIError.badResponse
    }
    guard let http = response as? HTTPURLResponse else {
      throw NotesAPIError.badResponse
    }
    return (http.statusCode, body)
  }

  /// The codes that mean the network is down; every other code reads as badResponse.
  private static let connectionLostCodes: Set<URLError.Code> = [
    .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
    .notConnectedToInternet, .networkConnectionLost, .secureConnectionFailed,
    .serverCertificateUntrusted,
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
      return try JSONDecoder().decode(type, from: body)
    } catch {
      throw NotesAPIError.badResponse
    }
  }
}

/// A note put's body, whose hand-written encode sends `blob` as a literal null, which the server's contract
/// requires: the synthesized one omits the key.
private struct PutNoteBody: Encodable {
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

private struct PutKeyringBody: Encodable {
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
