import Foundation

/// The real HTTP client (PLAN.md, Server contract). Injected base URL so the
/// end-to-end tests can run plain HTTP against a lab instance.
public struct URLSessionNotesAPI: NotesAPI {
    let baseURL: URL
    let session: URLSession

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public func changes(since: Int, limit: Int) async throws -> ChangesResponse {
        var components = URLComponents(url: baseURL.appendingPathComponent("v1/changes"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "since", value: String(since)),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        guard let requestURL = components?.url else {
            throw NotesAPIError.badResponse
        }
        let (status, data) = try await send(URLRequest(url: requestURL))
        guard status == 200 else {
            throw httpError(status)
        }
        return try decode(ChangesResponse.self, data)
    }

    public func putNote(id: String, baseVersion: Int, deleted: Bool, blob: Data?) async throws -> PutNoteResponse {
        let body = PutNoteBody(baseVersion: baseVersion, deleted: deleted, blob: blob)
        return try await put(
            path: "v1/notes/\(id)", body: body,
            onSuccess: { try decode(PutNoteResponse.self, $0) },
            onConflict: { data in
                let current = try decode(ConflictResponse<NoteRow>.self, data).current
                return NotesAPIError.conflict(note: current)
            }
        )
    }

    public func getKeyring() async throws -> KeyringResponse? {
        let (status, data) = try await send(URLRequest(url: baseURL.appendingPathComponent("v1/keyring")))
        if status == 404 {
            return nil
        }
        guard status == 200 else {
            throw httpError(status)
        }
        return try decode(KeyringResponse.self, data)
    }

    public func putKeyring(baseVersion: Int, blob: Data) async throws -> Int {
        let body = PutKeyringBody(baseVersion: baseVersion, blob: blob)
        return try await put(
            path: "v1/keyring", body: body,
            onSuccess: { try decode(PutKeyringResponse.self, $0).version },
            onConflict: { data in
                let current = try decode(ConflictResponse<KeyringResponse>.self, data).current
                guard let current else { throw NotesAPIError.badResponse }
                return NotesAPIError.conflictKeyring(version: current.version, blob: current.blob)
            }
        )
    }

    // MARK: plumbing

    private func put<Body: Encodable, Response>(
        path: String, body: Body,
        onSuccess: (Data) throws -> Response,
        onConflict: (Data) throws -> NotesAPIError
    ) async throws -> Response {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (status, data) = try await send(request)
        if status == 200 {
            return try onSuccess(data)
        }
        if status == 409 {
            throw try onConflict(data)
        }
        throw httpError(status)
    }

    /// Sends the request; a transport failure is .network for URLError and
    /// .badResponse for anything else.
    private func send(_ request: URLRequest) async throws -> (status: Int, data: Data) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is URLError {
            throw NotesAPIError.network
        } catch {
            throw NotesAPIError.badResponse
        }
        guard let http = response as? HTTPURLResponse else {
            throw NotesAPIError.badResponse
        }
        return (http.statusCode, data)
    }

    private func httpError(_ status: Int) -> NotesAPIError {
        switch status {
        case 400: return .badRequest
        case 413: return .tooLarge
        case 500...599: return .serverError(status)
        default: return .badResponse
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw NotesAPIError.badResponse
        }
    }
}

/// The PUT note body; `blob` is present as null exactly when deleted is true,
/// the shape the server contract requires (an omitted key would also decode in
/// Go, but null is what the contract states).
private struct PutNoteBody: Encodable {
    let baseVersion: Int
    let deleted: Bool
    let blob: Data?

    enum CodingKeys: String, CodingKey {
        case baseVersion = "base_version"
        case deleted
        case blob
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(baseVersion, forKey: .baseVersion)
        try container.encode(deleted, forKey: .deleted)
        if let blob {
            try container.encode(blob, forKey: .blob)
        } else {
            try container.encodeNil(forKey: .blob)
        }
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

/// 409 responses carry the current row (or null) under "current".
private struct ConflictResponse<T: Decodable>: Decodable {
    let current: T?
}

private struct PutKeyringResponse: Decodable {
    let version: Int
}
