import Foundation

/// The real HTTP client. Injected base URL so the end-to-end tests can run
/// plain HTTP against a lab instance.
public struct URLSessionNotesAPI: NotesAPI {
    let baseURL: URL
    let session: URLSession

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public func changes(since: Int) async throws -> ChangesResponse {
        let (status, data) = try await get(
            "v1/changes",
            query: [URLQueryItem(name: "since", value: String(since))]
        )
        guard status == 200 else {
            throw httpError(status)
        }
        return try decode(ChangesResponse.self, data)
    }

    public func putNote(id: String, baseVersion: Int, deleted: Bool, blob: Data?) async throws -> Int {
        let body = PutNoteBody(baseVersion: baseVersion, deleted: deleted, blob: blob)
        return try await put(
            path: "v1/notes/\(id)", body: body,
            onSuccess: { try decode(VersionResponse.self, $0).version },
            onConflict: { data in
                let current = try decode(ConflictResponse<NoteRow>.self, data).current
                return NotesAPIError.conflict(note: current)
            }
        )
    }

    public func getKeyring() async throws -> KeyringResponse? {
        let (status, data) = try await get("v1/keyring")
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
            onSuccess: { try decode(VersionResponse.self, $0).version },
            onConflict: { data in
                NotesAPIError.conflictKeyring(version: try decode(VersionResponse.self, data).version)
            }
        )
    }

    // MARK: plumbing

    private func get(_ path: String, query: [URLQueryItem]? = nil) async throws -> (status: Int, data: Data) {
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

    private func put<Body: Encodable, Response>(
        path: String, body: Body,
        onSuccess: (Data) throws -> Response,
        onConflict: (Data) throws -> NotesAPIError
    ) async throws -> Response {
        var request = URLRequest(url: try url(path: path))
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

/// `blob` is sent as null when deleted — Go would also decode an omitted
/// key, but the contract states null.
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

/// A note 409 carries the current row (or null) under "current".
private struct ConflictResponse<T: Decodable>: Decodable {
    let current: T?
}

/// Both PUT endpoints answer `{"version"}` on 200 and on a keyring 409.
private struct VersionResponse: Decodable {
    let version: Int
}
