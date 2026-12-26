public import Foundation
public import NotesLog

public struct NoteRow: Decodable, Sendable, Equatable {
  public let id: String
  public let versions: SavedVersions
  public let content: NoteContent
  public let updatedAt: Int

  public init(id: String, versions: SavedVersions, content: NoteContent, updatedAt: Int) {
    self.id = id
    self.versions = versions
    self.content = content
    self.updatedAt = updatedAt
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try WireForm.noteID(
      container.decode(String.self, forKey: .id),
      in: "\(placeInAnAnswer: container.codingPath + [CodingKeys.id])")
    versions = try container.decodeOfASave(forKey: .versions)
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
    case id, versions, deleted, blob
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

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    epoch = try container.decodeEpoch(forKey: .epoch)
    notes = try container.decode([NoteRow].self, forKey: .notes)
    next = try container.decode(Int.self, forKey: .next)
    hasMore = try container.decode(Bool.self, forKey: .hasMore)
  }
}

public struct KeyringResponse: Decodable, Sendable, Equatable, NotShown {
  public let version: Int
  public let blob: Data

  public init(version: Int, blob: Data) {
    self.version = version
    self.blob = blob
  }
}

public enum NoteContent: Sendable, Equatable, NotShown {
  case live(Data)
  case deleted
}

public enum PutNoteOutcome: Sendable, Equatable {
  /// The versions the note stands on now.
  case applied(SavedVersions)
  /// `current` is the row that stands, whose versions the base did not cover.
  case conflict(current: NoteRow)
  /// The put named another start's epoch, and the server wrote nothing.
  case otherEpoch
}

public enum KeyringState: Sendable, Equatable {
  case present(KeyringResponse)
  case absent
}

/// The server's answer to a read of the keyring.
public struct KeyringRead: Sendable, Equatable {
  /// The start of the server that answered (PLAN.md, "Server contract", Versions). A put that rests on what this read
  /// found names it, and is refused where the server was started since, on another database it may be.
  public let epoch: String
  public let keyring: KeyringState

  public init(epoch: String, keyring: KeyringState) {
    self.epoch = epoch
    self.keyring = keyring
  }
}

/// The server's answer to a keyring put, the status alone: the next read of the keyring gives its version.
public enum PutKeyringOutcome: Sendable, Equatable {
  case applied
  case conflict
  /// The put named another start's epoch, and the server wrote nothing.
  case otherEpoch
}

public enum NotesAPIError: ErrorForTheLog, Sendable, Equatable {
  case badRequest
  case tooLarge
  case network
  case serverError(Int)
  case badResponse
  case refusedAnswer(RefusedAnswer)
  /// Whoever answered did not show that it is the server: `code` is the URL error's, and nothing was sent.
  case untrustedServer(code: Int)
  /// A path of this app's form is none of the server's: the two are of different forms (PLAN.md, Endpoints).
  case otherForm
  /// The caller's task was cancelled before the server answered: nothing is known about the server.
  case cancelled

  public var lineInTheLog: LogLine {
    switch self {
    case .badRequest: "badRequest"
    case .tooLarge: "tooLarge"
    case .network: "network"
    case .serverError(let status): "serverError(\(status))"
    case .badResponse: "badResponse"
    case .refusedAnswer(let answer): "refusedAnswer(\(answer))"
    case .untrustedServer(let code): "untrustedServer(code: \(code))"
    case .otherForm: "otherForm"
    case .cancelled: "cancelled"
    }
  }
}

/// The `epoch` of a put is that of the read of the keyring that its sender acted on.
public protocol NotesAPI: Sendable {
  func changes(since: Int) async throws -> ChangesResponse
  /// `sameAsBase` says that the content is the very version `base` names, put back because the server lost it.
  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome
  func keyring() async throws -> KeyringRead
  func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws -> PutKeyringOutcome
}
