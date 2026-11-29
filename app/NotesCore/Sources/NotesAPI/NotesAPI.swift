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

    /// The wire's shape rule is enforced on decode: a row whose `deleted`
    /// flag and `blob` disagree, or that omits `blob`, is a shape failure —
    /// never a row with defaults filled in.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        version = try container.decode(Int.self, forKey: .version)
        deleted = try container.decode(Bool.self, forKey: .deleted)
        guard container.contains(.blob) else {
            throw DecodingError.keyNotFound(
                CodingKeys.blob,
                .init(codingPath: decoder.codingPath, debugDescription: "blob is missing"))
        }
        blob = try container.decode(Data?.self, forKey: .blob)
        updatedAt = try container.decode(Int.self, forKey: .updatedAt)
        guard deleted == (blob == nil) else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "deleted is true exactly when blob is null"))
        }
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

public struct KeyringResponse: Decodable, Sendable, Equatable {
    public let version: Int
    public let blob: Data

    public init(version: Int, blob: Data) {
        self.version = version
        self.blob = blob
    }
}

/// What a note put writes: a living note's blob, or the delete.
///
/// The wire has no separate delete call — deletion rides an upload whose
/// `blob` is null — so one value carries the decision and the body's
/// `deleted` flag and `blob` cannot disagree.
public enum NoteContent: Sendable, Equatable {
    case live(Data)
    case deleted
}

/// PUT note's answer: the write landed at this version, or the server's
/// current row beat it and the caller decides what to keep.
public enum PutNoteOutcome: Sendable, Equatable {
    case applied(version: Int)
    /// The current row is nil when the server has none — a positive base
    /// against a restored database.
    case conflict(current: NoteRow?)
}

/// The account keyring's presence, asked for at every sync and before every
/// password flow.
public enum KeyringState: Sendable, Equatable {
    case present(KeyringResponse)
    /// Not set up yet — this is the first device.
    case absent
}

/// PUT keyring's answer: the write landed at this version, or another device
/// changed the password first and nothing was written.
public enum PutKeyringOutcome: Sendable, Equatable {
    case applied(version: Int)
    case conflict(currentVersion: Int)
}

/// A transport or server failure the caller branches on; a conflict is not
/// one of these — it is an outcome of the put that got it.
public enum NotesAPIError: Error, Sendable, Equatable {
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
    /// Puts one note and answers what the server did with it.
    ///
    /// A `.deleted` content is the wire's delete: the body's `deleted` flag
    /// rides true and the `blob` null. A conflict is a branch-on answer, not
    /// a thrown failure.
    func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome
    /// Asks whether the account keyring exists.
    func getKeyring() async throws -> KeyringState
    /// Replaces the keyring at a base version.
    ///
    /// A conflict means another device changed the password first; nothing
    /// was written.
    func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome
}
