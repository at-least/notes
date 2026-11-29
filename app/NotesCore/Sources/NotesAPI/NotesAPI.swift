import Foundation

/// One server note row: `blob` is null exactly when `deleted` is true.
public struct NoteRow: Decodable, Sendable, Equatable {
    public let id: String
    public let version: Int
    public let deleted: Bool
    public let blob: Data?
    public let updatedAt: Int

    public init(id: String, version: Int, deleted: Bool, blob: Data?, updatedAt: Int) {
        self.id = id
        self.version = version
        self.deleted = deleted
        self.blob = blob
        self.updatedAt = updatedAt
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
    public let more: Bool

    public init(epoch: String, notes: [NoteRow], next: Int, more: Bool) {
        self.epoch = epoch
        self.notes = notes
        self.next = next
        self.more = more
    }
}

public struct KeyringResponse: Decodable, Sendable {
    public let version: Int
    public let blob: Data

    public init(version: Int, blob: Data) {
        self.version = version
        self.blob = blob
    }
}

public enum NotesAPIError: Error, Sendable, Equatable {
    /// PUT note 409. The current row is null when the note is gone but
    /// baseVersion was positive (server database restored).
    case conflict(note: NoteRow?)
    /// PUT keyring 409: another device changed the password.
    case conflictKeyring(version: Int)
    case badRequest
    case tooLarge
    case network
    case serverError(Int)
    case badResponse
}

public protocol NotesAPI: Sendable {
    /// Returns one page of the server's changes after `since`.
    ///
    /// The server pages at a fixed 500 rows; there is no limit parameter.
    func changes(since: Int) async throws -> ChangesResponse
    /// Puts one note row and returns its new version.
    ///
    /// A nil `blob` deletes the note — the wire's `deleted` flag exists
    /// exactly when the blob is null, so one parameter cannot lie about the
    /// other.
    func putNote(id: String, baseVersion: Int, blob: Data?) async throws -> Int
    /// nil: the keyring is not set up yet — this is the first device.
    func getKeyring() async throws -> KeyringResponse?
    func putKeyring(baseVersion: Int, blob: Data) async throws -> Int
}
