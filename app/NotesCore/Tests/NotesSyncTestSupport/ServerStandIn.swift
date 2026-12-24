#if DEBUG
  public import Foundation
  public import NotesAPI

  /// What the server does with a request, as one value: the stand-ins for it (`FakeNotesAPI` in this package's tests,
  /// `FakeServerAPI` in the app) each keep one and add what is their own, files, holds and faults.
  ///
  /// This file is also compiled into both apps' Debug builds (`app/project.yml`).
  public struct ServerStandIn: Codable, Sendable {
    public struct Row: Codable, Equatable, Sendable {
      public var version: Int
      public var seq: Int
      public var isDeleted: Bool
      public var blob: Data?
      public var updatedAt: Int

      enum CodingKeys: String, CodingKey {
        case version, seq, blob, updatedAt
        case isDeleted = "deleted"
      }
    }

    /// The database as it stood: a snapshot that a restore puts back.
    public struct Copy: Sendable {
      fileprivate let notes: [String: Row]
      fileprivate let keyring: KeyringResponse?
    }

    /// The server's own size of a page.
    public static let pageSize = 500

    public private(set) var notes: [String: Row] = [:]
    private var keyringVersion = 0
    private var keyringBlob: Data?
    /// The times the server was started: each start has an epoch of its own.
    private var starts = 1

    enum CodingKeys: String, CodingKey {
      case notes, keyringVersion, keyringBlob, nextSeq, starts
    }

    /// The seq of the last change, which the next one is past, as the server counts from the rows it holds.
    private var lastSeq: Int { notes.values.map(\.seq).max() ?? 0 }

    public init() {}

    /// A UI test writes the file it is kept in too, and leaves out what it does not set.
    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      notes = try container.decodeIfPresent([String: Row].self, forKey: .notes) ?? [:]
      keyringVersion = try container.decodeIfPresent(Int.self, forKey: .keyringVersion) ?? 0
      keyringBlob = try container.decodeIfPresent(Data.self, forKey: .keyringBlob)
      starts = try container.decodeIfPresent(Int.self, forKey: .starts) ?? 1
      guard Set(notes.values.map(\.seq)).count == notes.count else {
        throw DecodingError.dataCorruptedError(
          forKey: .notes, in: container,
          debugDescription: "two rows of the stand-in for the server hold one seq")
      }
    }

    /// `nextSeq` is the last seq taken: a test that writes a row into the file gives it the one after.
    public func encode(to encoder: any Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(notes, forKey: .notes)
      try container.encode(keyringVersion, forKey: .keyringVersion)
      try container.encodeIfPresent(keyringBlob, forKey: .keyringBlob)
      try container.encode(lastSeq, forKey: .nextSeq)
      try container.encode(starts, forKey: .starts)
    }

    public var epoch: String { "epoch\(starts)" }

    // MARK: Requests

    public func changes(since: Int, pageSize: Int = Self.pageSize) -> ChangesResponse {
      let page =
        notes
        .filter { $0.value.seq > since }
        .sorted { $0.value.seq < $1.value.seq }
        .prefix(pageSize)
      return ChangesResponse(
        epoch: epoch, notes: page.map { Self.noteRow($0.key, $0.value) },
        next: page.last?.value.seq ?? since, hasMore: page.count == pageSize)
    }

    public mutating func putNote(id: String, baseVersion: Int, content: NoteContent, now: Int)
      throws(NotesAPIError) -> PutNoteOutcome
    {
      guard id.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/) != nil
      else { throw .badRequest }
      let existing = notes[id]
      if let existing, existing.version != baseVersion {
        return .conflict(current: Self.noteRow(id, existing))
      }
      if existing == nil, baseVersion != 0 { return .conflict(current: nil) }
      let version = (existing?.version ?? 0) + 1
      let blob: Data? = if case .live(let sent) = content { sent } else { nil }
      place(id: id, version: version, blob: blob, now: now)
      return .applied(version: version)
    }

    public var keyring: KeyringState {
      keyringBlob.map { .present(KeyringResponse(version: keyringVersion, blob: $0)) } ?? .absent
    }

    public mutating func putKeyring(baseVersion: Int, blob: Data) throws(NotesAPIError)
      -> PutKeyringOutcome
    {
      if keyringBlob != nil, keyringVersion != baseVersion { return .conflict }
      if keyringBlob == nil, baseVersion != 0 { throw .badRequest }
      keyringVersion = baseVersion + 1
      keyringBlob = blob
      return .applied
    }

    // MARK: What a request does not do

    /// Writes a row whatever stands there, as no request can.
    public mutating func place(id: String, version: Int, blob: Data?, now: Int) {
      notes[id] = Row(
        version: version, seq: lastSeq + 1, isDeleted: blob == nil, blob: blob, updatedAt: now)
    }

    /// Another device's save, made from the row that stands: its blob, or nil for its delete.
    public mutating func saveElsewhere(id: String, blob: Data?, now: Int) {
      place(id: id, version: (notes[id]?.version ?? 0) + 1, blob: blob, now: now)
    }

    public mutating func setKeyring(_ blob: Data?) {
      keyringVersion += 1
      keyringBlob = blob
    }

    /// The database as it stands; `id`, where given, is a note that was first saved after the copy was made.
    public func copy(without id: String? = nil) -> Copy {
      let keyring: KeyringResponse? = if case .present(let held) = keyring { held } else { nil }
      return Copy(notes: notes.filter { $0.key != id }, keyring: keyring)
    }

    /// The server is started again on `copy` in the place of its database.
    public mutating func restore(_ copy: Copy) {
      notes = copy.notes
      keyringVersion = copy.keyring?.version ?? 0
      keyringBlob = copy.keyring?.blob
      starts += 1
    }

    /// The server is started again with no database: it holds no note and no keyring.
    public mutating func empty() {
      restore(Copy(notes: [:], keyring: nil))
    }

    /// The server is started again on the database it had.
    public mutating func startAgain() {
      starts += 1
    }

    private static func noteRow(_ id: String, _ row: Row) -> NoteRow {
      NoteRow(
        id: id, version: row.version, content: row.blob.map(NoteContent.live) ?? .deleted,
        updatedAt: row.updatedAt)
    }
  }
#endif
