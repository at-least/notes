import Foundation

public struct NoteRow: Decodable, Sendable, Equatable {
    public let id: String
    public let version: Int
    public let content: NoteContent
    public let updatedAt: Int

    public init(id: String, version: Int, content: NoteContent, updatedAt: Int) {
        self.id = id
        self.version = version
        self.content = content
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        version = try container.decode(Int.self, forKey: .version)
        let deleted = try container.decode(Bool.self, forKey: .deleted)
        guard container.contains(.blob) else {
            throw DecodingError.keyNotFound(
                CodingKeys.blob,
                .init(codingPath: decoder.codingPath, debugDescription: "blob is missing"))
        }
        switch (deleted, try container.decode(Data?.self, forKey: .blob)) {
        case (false, let blob?):
            content = .live(blob)
        case (true, nil):
            content = .deleted
        default:
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "deleted is true exactly when blob is null"))
        }
        updatedAt = try container.decode(Int.self, forKey: .updatedAt)
    }

    enum CodingKeys: String, CodingKey {
        case id, version, deleted, blob
        case updatedAt = "updated_at"
    }
}

public struct ChangesResponse: Decodable, Sendable {
    public let epoch: String
    public let notes: [NoteRow]
    public let next: Int
    public let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case epoch, notes, next
        case hasMore = "more"
    }

    public init(epoch: String, notes: [NoteRow], next: Int, hasMore: Bool) {
        self.epoch = epoch
        self.notes = notes
        self.next = next
        self.hasMore = hasMore
    }
}

public struct KeyringResponse: Decodable, Sendable, Equatable {
    public let version: Int
    public let blob: Data

    public init(version: Int, blob: Data) {
        self.version = version
        self.blob = blob
    }
}

public enum NoteContent: Sendable, Equatable {
    case live(Data)
    case deleted
}

public enum PutNoteOutcome: Sendable, Equatable {
    case applied(version: Int)
    case conflict(current: NoteRow?)
}

public enum KeyringState: Sendable, Equatable {
    case present(KeyringResponse)
    case absent
}

/// The server's answer to a keyring put, the status alone: the next read of the keyring gives its version.
public enum PutKeyringOutcome: Sendable, Equatable {
    case applied
    case conflict
}

public enum NotesAPIError: Error, Sendable, Equatable {
    case badRequest
    case tooLarge
    case network
    case serverError(Int)
    case badResponse
    /// The caller's task was cancelled before the server answered: nothing is known about the server.
    case cancelled
}

public protocol NotesAPI: Sendable {
    func changes(since: Int) async throws -> ChangesResponse
    func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome
    func keyring() async throws -> KeyringState
    func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome
}
