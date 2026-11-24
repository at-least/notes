import Foundation

/// One note row as the server reports it (PLAN.md, Server contract). `blob`
/// is null exactly when `deleted` is true.
public struct NoteRow: Codable, Sendable, Equatable {
    public let id: String
    public let version: Int
    public let seq: Int
    public let deleted: Bool
    public let blob: Data?
    public let updatedAt: Int

    public init(id: String, version: Int, seq: Int, deleted: Bool, blob: Data?, updatedAt: Int) {
        self.id = id
        self.version = version
        self.seq = seq
        self.deleted = deleted
        self.blob = blob
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, version, seq, deleted, blob
        case updatedAt = "updated_at"
    }
}

public struct ChangesResponse: Codable, Sendable {
    public let epoch: String
    public let notes: [NoteRow]
    public let next: Int
    public let more: Bool

    public init(epoch: String, notes: [NoteRow], next: Int, more: Bool) {
        self.epoch = epoch
        self.notes = notes
        self.next = next
        self.more = more
    }
}

public struct PutNoteResponse: Codable, Sendable {
    public let version: Int
    public let seq: Int

    public init(version: Int, seq: Int) {
        self.version = version
        self.seq = seq
    }
}

/// nil blob is the 404 before first setup.
public struct KeyringResponse: Codable, Sendable {
    public let version: Int
    public let blob: Data

    public init(version: Int, blob: Data) {
        self.version = version
        self.blob = blob
    }
}

public enum NotesAPIError: Error, Sendable, Equatable {
    /// PUT note 409; note is null when baseVersion > 0 and the note is gone
    /// (server database restored).
    case conflict(note: NoteRow?)
    /// PUT keyring 409: another device changed the password.
    case conflictKeyring(version: Int, blob: Data)
    case badRequest
    case tooLarge
    case network
    case serverError(Int)
    case badResponse
}

/// The server contract (PLAN.md). URLSessionNotesAPI is the real client; the
/// sync tests drive a fake that applies the same rules.
public protocol NotesAPI: Sendable {
    func changes(since: Int, limit: Int) async throws -> ChangesResponse
    func putNote(id: String, baseVersion: Int, deleted: Bool, blob: Data?) async throws -> PutNoteResponse
    /// nil means the keyring is not set up yet (404): this is the first device.
    func getKeyring() async throws -> KeyringResponse?
    /// Returns the new version; 409 throws conflictKeyring.
    func putKeyring(baseVersion: Int, blob: Data) async throws -> Int
}
