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
        fatalError("unimplemented (stage 4)")
    }

    public func putNote(id: String, baseVersion: Int, deleted: Bool, blob: Data?) async throws -> PutNoteResponse {
        fatalError("unimplemented (stage 4)")
    }

    public func getKeyring() async throws -> KeyringResponse? {
        fatalError("unimplemented (stage 4)")
    }

    public func putKeyring(baseVersion: Int, blob: Data) async throws -> Int {
        fatalError("unimplemented (stage 4)")
    }
}
