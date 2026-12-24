#if DEBUG
  public import Foundation
  public import NotesAPI

  /// What the server does with a request, as one value: the stand-ins for it (`FakeNotesAPI` in this package's tests,
  /// `FakeServerAPI` in the app) each keep one and add what is their own, files, holds and faults.
  ///
  /// This file is also compiled into both apps' Debug builds (`app/project.yml`).
  public struct ServerStandIn: Codable, Sendable {
    public struct Row: Codable, Equatable, Sendable {
      public var versions: SavedVersions
      /// The number of the note's last save, which a version put back does not take over.
      public var saveNumber: Int
      public var seq: Int
      public var isDeleted: Bool
      public var blob: Data?
      public var updatedAt: Int

      enum CodingKeys: String, CodingKey {
        case versions, saveNumber, seq, blob, updatedAt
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
    private var starts: Int

    enum CodingKeys: String, CodingKey {
      case notes, keyringVersion, keyringBlob, nextSeq, starts
    }

    /// The seq of the last change, which the next one is past, as the server counts from the rows it holds.
    private var lastSeq: Int { notes.values.map(\.seq).max() ?? 0 }

    public init(started starts: Int = 1) {
      self.starts = starts
    }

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

    public var epoch: String { "e\(starts)" }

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

    /// Answers as note-put-cases.json at the repository's root says, case by case.
    public mutating func putNote(
      id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, now: Int
    ) throws(NotesAPIError) -> PutNoteOutcome {
      guard
        id.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/) != nil,
        content != .live(Data()), !sameAsBase || (!base.isEmpty && content != .deleted)
      else { throw .badRequest }
      let standing = notes[id]
      if let standing, !base.covers(standing.versions) {
        return .conflict(current: Self.noteRow(id, standing))
      }
      var numbers = Self.numbers(of: base)
      let (number, overflows) = max(standing?.saveNumber ?? 0, numbers[epoch, default: 0])
        .addingReportingOverflow(1)
      guard !overflows else { throw .badRequest }
      if !sameAsBase { numbers[epoch] = number }
      let versions = Self.versions(numbers)
      let blob: Data? = if case .live(let sent) = content { sent } else { nil }
      place(id: id, versions: versions, saveNumber: number, blob: blob, now: now)
      return .applied(versions)
    }

    // `SavedVersions` gives its numbers to nobody, and what the server counts with them it counts here
    private static func numbers(of versions: SavedVersions) -> [String: Int] {
      guard
        let numbers = try? JSONDecoder().decode([String: Int].self, from: Data(versions.json.utf8))
      else { fatalError("the versions \(versions.json) are no object of numbers") }
      return numbers
    }

    private static func versions(_ numbers: [String: Int]) -> SavedVersions {
      guard let data = try? JSONEncoder().encode(numbers),
        let versions = try? JSONDecoder().decode(SavedVersions.self, from: data)
      else { fatalError("\(numbers) are no saved versions") }
      return versions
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
    public mutating func place(
      id: String, versions: SavedVersions, saveNumber: Int, blob: Data?, now: Int
    ) {
      notes[id] = Row(
        versions: versions, saveNumber: saveNumber, seq: lastSeq + 1, isDeleted: blob == nil,
        blob: blob, updatedAt: now)
    }

    /// Another device's save, made from the row that stands: its blob, or nil for its delete.
    public mutating func saveElsewhere(id: String, blob: Data?, now: Int) {
      let answer = Result { () throws(NotesAPIError) in
        try putNote(
          id: id, base: notes[id]?.versions ?? .none, sameAsBase: false,
          content: blob.map(NoteContent.live) ?? .deleted, now: now)
      }
      guard case .success(.applied) = answer else {
        fatalError("another device's save of \(id) was answered \(answer)")
      }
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
        id: id, versions: row.versions, content: row.blob.map(NoteContent.live) ?? .deleted,
        updatedAt: row.updatedAt)
    }
  }
#endif
