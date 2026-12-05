import Foundation

public struct URLSessionNotesAPI: NotesAPI {
    /// Injected base URL so the end-to-end tests can run plain HTTP against a
    /// lab instance.
    private let baseURL: URL
    private let session: URLSession

    /// The session the app runs on, made once per process.
    ///
    /// It gives up on a request that sends nothing for 20 s (PLAN's
    /// Assumptions table holds the figure). The shared session's default
    /// (60 s) held the editor and every form that long on a connection that
    /// hung. It is an idle timeout, measured between packets, not over the
    /// whole request: an upload that keeps sending is never cut, however
    /// large the note.
    static let appSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 20
        // Every answer is the server's own: none from a cache, and no
        // cookie carried from one request to the next.
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    /// The app's client, on the session of its own.
    public init(baseURL: URL) {
        self.init(baseURL: baseURL, session: Self.appSession)
    }

    /// On a session of the caller's: the tests' stubbed one.
    public init(baseURL: URL, session: URLSession) {
        self.baseURL = baseURL
        self.session = session
    }

    public func changes(since: Int) async throws -> ChangesResponse {
        let (status, body) = try await get(
            "v1/changes",
            query: [URLQueryItem(name: "since", value: String(since))]
        )
        guard status == 200 else {
            throw httpError(status)
        }
        return try decode(ChangesResponse.self, from: body)
    }

    public func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome {
        var request = URLRequest(url: try url(path: "v1/notes/\(id.lowercased())"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(PutNoteBody(baseVersion: baseVersion, content: content))
        let (status, body) = try await send(request)
        switch status {
        case 200:
            return .applied(version: try decode(VersionResponse.self, from: body).version)
        case 409:
            return .conflict(current: try decode(ConflictResponse<NoteRow>.self, from: body).current)
        default:
            throw httpError(status)
        }
    }

    public func getKeyring() async throws -> KeyringState {
        let (status, body) = try await get("v1/keyring")
        switch status {
        case 200:
            return .present(try decode(KeyringResponse.self, from: body))
        case 404:
            // Not a failure: no keyring is the first device's answer.
            return .absent
        default:
            throw httpError(status)
        }
    }

    public func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
        var request = URLRequest(url: try url(path: "v1/keyring"))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(PutKeyringBody(baseVersion: baseVersion, blob: blob))
        let (status, body) = try await send(request)
        switch status {
        case 200:
            return .applied(version: try decode(VersionResponse.self, from: body).version)
        case 409:
            return .conflict(currentVersion: try decode(VersionResponse.self, from: body).version)
        default:
            throw httpError(status)
        }
    }

    // MARK: plumbing

    private func get(_ path: String, query: [URLQueryItem]? = nil) async throws -> (status: Int, body: Data) {
        try await send(URLRequest(url: try url(path: path, query: query)))
    }

    private func url(path: String, query: [URLQueryItem]? = nil) throws -> URL {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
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
            throw Self.connectionLostCodes.contains(error.code) ? NotesAPIError.network : NotesAPIError.badResponse
        } catch {
            throw NotesAPIError.badResponse
        }
        guard let http = response as? HTTPURLResponse else {
            throw NotesAPIError.badResponse
        }
        return (http.statusCode, body)
    }

    /// The codes that mean the connection never produced a server answer.
    ///
    /// Any other transport failure — a cancelled task above all — is not
    /// "the network is down", and reads as a response this client cannot use.
    private static let connectionLostCodes: Set<URLError.Code> = [
        .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
        .notConnectedToInternet, .networkConnectionLost, .secureConnectionFailed,
        .serverCertificateUntrusted,
    ]

    private func httpError(_ status: Int) -> NotesAPIError {
        switch status {
        case 400: return .badRequest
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

/// The wire's put body: all three keys always present, `blob` null exactly
/// when `deleted` is true.
///
/// The custom encode is what sends the literal null: synthesized Codable
/// would omit the key (`encodeIfPresent`), and the contract states null.
private struct PutNoteBody: Encodable {
    let baseVersion: Int
    let deleted: Bool
    let blob: Data?

    init(baseVersion: Int, content: NoteContent) {
        self.baseVersion = baseVersion
        switch content {
        case .live(let blob):
            deleted = false
            self.blob = blob
        case .deleted:
            deleted = true
            self.blob = nil
        }
    }

    enum CodingKeys: String, CodingKey {
        case baseVersion = "base_version"
        case deleted
        case blob
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(baseVersion, forKey: .baseVersion)
        try container.encode(deleted, forKey: .deleted)
        try container.encode(blob, forKey: .blob)
    }
}

private struct PutKeyringBody: Encodable {
    let baseVersion: Int
    let blob: Data

    enum CodingKeys: String, CodingKey {
        case baseVersion = "base_version"
        case blob
    }
}

private struct ConflictResponse<T: Decodable>: Decodable {
    let current: T?
}

/// Both PUT endpoints answer `{"version"}` on 200 and on a keyring 409.
private struct VersionResponse: Decodable {
    let version: Int
}
