public import CryptoKit
public import Foundation
public import NotesAPI
public import NotesCrypto

public actor FakeNotesAPI: NotesAPI {
  private var server = ServerStandIn()
  private var clock = clockStart
  var maxPageSize = ServerStandIn.pageSize
  var maxPageBytes = ServerStandIn.pageBytes
  var networkDown = false
  var pullsDown = false
  var losesResponseAfterApply = false
  /// The connection breaks once the server took a put, and the system sends the request again by itself, to a server that
  /// was started since: the sender hears of the second transmission alone.
  var startsAgainAndHearsThePutTwice = false
  var editDuringPut: (@Sendable (String) async -> Void)?
  var changesWait: (@Sendable () async -> Void)?
  var keyringWait: (@Sendable () async -> Void)?
  var putErrors: [String: NotesAPIError] = [:]

  private var putNoteIDs: [String] = []
  private var changesSinces: [Int] = []
  private var keyringsAsked = 0

  public static let clockStart = 1_700_000_000_000

  public init() {}

  public func changes(since: Int) async throws -> ChangesResponse {
    if networkDown || pullsDown { throw NotesAPIError.network }
    changesSinces.append(since)
    await changesWait?()
    // URLSession answers a request of a cancelled task with URLError.cancelled, which the client reads as this.
    if Task.isCancelled { throw NotesAPIError.cancelled }
    return server.changes(since: since, pageSize: maxPageSize, pageBytes: maxPageBytes)
  }

  public func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    if networkDown { throw NotesAPIError.network }
    putNoteIDs.append(id)
    if let forced = putErrors[id] { throw forced }
    await editDuringPut?(id)
    let outcome = try server.putNote(
      id: id, base: base, sameAsBase: sameAsBase, content: content, epoch: epoch,
      now: tick())
    if losesResponseAfterApply, case .applied = outcome { throw NotesAPIError.network }
    if startsAgainAndHearsThePutTwice {
      startsAgainAndHearsThePutTwice = false
      server.startAgain()
      return try server.putNote(
        id: id, base: base, sameAsBase: sameAsBase, content: content, epoch: epoch, now: tick())
    }
    return outcome
  }

  public func keyring() async throws -> KeyringRead {
    keyringsAsked += 1
    await keyringWait?()
    if networkDown { throw NotesAPIError.network }
    return server.keyringRead
  }

  public func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
    -> PutKeyringOutcome
  {
    if networkDown { throw NotesAPIError.network }
    return try server.putKeyring(baseVersion: baseVersion, blob: blob, epoch: epoch)
  }

  public func setKeyring(_ blob: Data) {
    server.setKeyring(blob)
  }

  public func row(id: String) -> ServerStandIn.Row? {
    server.notes[id]
  }

  /// Another device's save, made from the row that stands: its blob, or nil for its delete.
  public func saveElsewhere(id: String, blob: Data?) {
    server.saveElsewhere(id: id, blob: blob, now: tick())
  }

  /// Another device's save of a locked note, sealed for the server as that device does.
  public func saveElsewhere(id: String, lock: LockedNote, key: SymmetricKey) throws {
    saveElsewhere(id: id, blob: try NotesCrypto.encryptLockedNote(lock, id: id, key: key))
  }

  /// The locked note that the server holds under `id`; nil where it holds no row or a deleted one.
  public func lock(id: String, key: SymmetricKey) throws -> LockedNote? {
    guard let blob = server.notes[id]?.blob else { return nil }
    return try NotesCrypto.decryptLockedNote(blob, id: id, key: key)
  }

  /// A row that no save makes.
  public func placeRow(id: String, versions: SavedVersions, saveNumber: Int, blob: Data?) {
    server.place(id: id, versions: versions, saveNumber: saveNumber, blob: blob, now: tick())
  }

  /// The server's database as it stands, for `restore`; `id`, where given, is a note first saved after the copy.
  public func copy(without id: String? = nil) -> ServerStandIn.Copy {
    server.copy(without: id)
  }

  public func restore(_ copy: ServerStandIn.Copy) {
    server.restore(copy)
  }

  /// The server begins again with an empty database, so with no keyring either.
  public func empty() {
    server.empty()
  }

  public func startAgain() {
    server.startAgain()
  }

  public func putCalls() -> [String] {
    putNoteIDs
  }

  public func changeCalls() -> [Int] {
    changesSinces
  }

  /// How often the keyring was asked for, answered or not: each run of a sync asks for it once.
  public func keyringCalls() -> Int {
    keyringsAsked
  }

  private func tick() -> Int {
    clock += 1
    return clock
  }
}

public actor ChangesGate {
  private var released = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  public init() {}

  public func wait() async {
    guard !released else { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  public func release() {
    released = true
    for waiter in waiters { waiter.resume() }
    waiters = []
  }
}
