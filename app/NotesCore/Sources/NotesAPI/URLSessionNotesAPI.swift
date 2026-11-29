import Foundation

public struct URLSessionNotesAPI: NotesAPI {
    /// Injected base URL so the end-to-end tests can run plain HTTP against a
    /// lab instance.
    let baseURL: URL
    let session: URLSession

    public init(baseURL: URL, session: URLSession = .shared) {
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

    public func putNote(id: String, baseVersion: Int, blob: Data?) async throws -> Int {
        return try await put(
            path: "v1/notes/\(id)",
            body: PutNoteBody(baseVersion: baseVersion, blob: blob),
            onConflict: { body in
                let current = try decode(ConflictResponse<NoteRow>.self, from: body).current
                return NotesAPIError.conflict(note: current)
            }
        )
    }

    public func getKeyring() async throws -> KeyringResponse? {
        let (status, body) = try await get("v1/keyring")
        if status == 404 {
            return nil
        }
        guard status == 200 else {
            throw httpError(status)
        }
        return try decode(KeyringResponse.self, from: body)
    }

    public func putKeyring(baseVersion: Int, blob: Data) async throws -> Int {
        return try await put(
            path: "v1/keyring",
            body: PutKeyringBody(baseVersion: baseVersion, blob: blob),
            onConflict: { body in
                NotesAPIError.conflictKeyring(version: try decode(VersionResponse.self, from: body).version)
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

    private func put(path: String, body: some Encodable, onConflict: (Data) throws -> NotesAPIError) async throws -> Int {
        var request = URLRequest(url: try url(path: path))
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (status, body) = try await send(request)
        if status == 200 {
            return try decode(VersionResponse.self, from: body).version
        }
        if status == 409 {
            throw try onConflict(body)
        }
        throw httpError(status)
    }

    private func send(_ request: URLRequest) async throws -> (status: Int, data: Data) {
        let body: Data
        let response: URLResponse
        do {
            (body, response) = try await session.data(for: request)
        } catch is URLError {
            throw NotesAPIError.network
        } catch {
            throw NotesAPIError.badResponse
        }
        guard let http = response as? HTTPURLResponse else {
            throw NotesAPIError.badResponse
        }
        return (http.statusCode, body)
    }

    private func httpError(_ status: Int) -> NotesAPIError {
        switch status {
        case 400: return .badRequest
        case 413: return .tooLarge
        case 500...599: return .serverError(status)
        default: return .badResponse
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw NotesAPIError.badResponse
        }
    }
}

/// `blob` is sent as null when deleted — Go would also decode an omitted
/// key, but the contract states null.
///
/// The custom encode is what sends it:
/// synthesized Codable would omit the key, because it encodes optionals
/// with encodeIfPresent. `deleted` goes on the wire as the null blob.
private struct PutNoteBody: Encodable {
    let baseVersion: Int
    let blob: Data?

    enum CodingKeys: String, CodingKey {
        case baseVersion = "base_version"
        case deleted
        case blob
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(baseVersion, forKey: .baseVersion)
        try container.encode(blob == nil, forKey: .deleted)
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
