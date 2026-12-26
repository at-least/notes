import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

/// A save that the server took and whose answer never came, and syncs that end between two requests: what this device
/// sent is known for its own the next time, so no copy of it is made and no delete is undone.
@Suite(.temporaryFolder)
struct LostAnswerAcceptanceTests {
  private let key = NotesCrypto.makeMasterKey()
  private let fake = FakeNotesAPI()
  private let password: Password = "lock password 12"

  private func devices() async throws -> (phone: Device, mac: Device) {
    await fake.setKeyring(try makeKeyringData(key: key))
    return (try await Device(fake: fake, key: key), try await Device(fake: fake, key: key))
  }

  /// What the person did with the note after the save whose answer was lost, or while it was on its way.
  enum Then: CaseIterable {
    case nothing, typedOn, typedOnDuringTheRequest, locked, deleted, deletedDuringTheRequest
    case undoneAndTypedOn
    case madeTooLargeThenShortened, madeTooLargeThenDeleted
  }

  @Test(arguments: Then.allCases, [true, false])
  func aSaveWhoseAnswerWasLostIsKnownForThisDevicesOwn(then: Then, isTheNotesFirst: Bool)
    async throws
  {
    let (phone, mac) = try await devices()
    let id = try await phone.write("typed", at: 1)
    if !isTheNotesFirst {
      #expect(await phone.sync.syncNow() == .idle)
      #expect(await mac.sync.syncNow() == .idle)
      try await phone.edit(id, to: "typed over", at: 2)
    }
    let sent = isTheNotesFirst ? "typed" : "typed over"
    let failed = FailedDuringTheRequest()
    switch then {
    case .typedOnDuringTheRequest:
      await fake.setEditDuringPut { _ in
        await failed.catching { try await phone.edit(id, to: "\(sent), and on", at: 3) }
      }
    case .deletedDuringTheRequest:
      await fake.setEditDuringPut { _ in
        await failed.catching { try await phone.delete(id, at: 3) }
      }
    default:
      break
    }
    await fake.setLoseResponseAfterApply(true)
    #expect(await phone.sync.syncNow() == .idle, "a lost answer was said to the person")
    await fake.setLoseResponseAfterApply(false)
    await fake.setEditDuringPut(nil)
    try await failed.rethrow()
    try #require(await fake.row(id: id) != nil, "the server did not take the save")

    let texts: [String]
    switch then {
    case .nothing:
      texts = [sent]
    case .typedOn:
      try await phone.edit(id, to: "\(sent), and on", at: 4)
      texts = ["\(sent), and on"]
    case .typedOnDuringTheRequest:
      texts = ["\(sent), and on"]
    case .locked:
      try await phone.lock(id, under: password, at: 4)
      texts = ["locked: \(sent)"]
    case .deleted:
      try await phone.delete(id, at: 4)
      texts = []
    case .deletedDuringTheRequest:
      texts = []
    case .undoneAndTypedOn:
      try await phone.undo(try await phone.delete(id, at: 4))
      try await phone.edit(id, to: "\(sent), and on", at: 5)
      texts = ["\(sent), and on"]
    case .madeTooLargeThenShortened, .madeTooLargeThenDeleted:
      try await phone.edit(id, to: "\(sent), far too much", at: 4)
      await fake.setPutError(id: id, error: .tooLarge)
      #expect(await phone.sync.syncNow() != .idle, "the server took what is too large")
      await fake.setPutError(id: id, error: nil)
      if then == .madeTooLargeThenDeleted {
        try await phone.delete(id, at: 5)
        texts = []
      } else {
        try await phone.edit(id, to: "\(sent), less", at: 5)
        texts = ["\(sent), less"]
      }
    }

    for device in [phone, mac, phone, mac] {
      #expect(await device.sync.syncNow() == .idle)
    }
    #expect(try await phone.texts(lockedUnder: password) == texts, "the phone")
    #expect(try await mac.texts(lockedUnder: password) == texts, "the Mac")
    #expect(try await phone.store.notes().allSatisfy { !$0.isWaiting })
  }

  /// The put that is refused tells the phone that the server has what the note holds, and nothing of it is left to send:
  /// the sync is cut there, and what is typed over the text elsewhere meets no edit of the phone's.
  @Test(arguments: [true, false])
  func aSaveMetAgainWhoseContentTheNoteStillHoldsWaitsNoMore(isLocked: Bool) async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.write("typed", at: 1)
    if isLocked { try await phone.lock(id, under: password, at: 2) }
    await fake.setLoseResponseAfterApply(true)
    _ = await phone.sync.syncNow()
    await fake.setLoseResponseAfterApply(false)
    let puts = await fake.putCalls().count
    await fake.setPullsDown(true)
    _ = await phone.sync.syncNow()
    await fake.setPullsDown(false)
    #expect(await fake.putCalls().count == puts + 1)
    #expect(try await phone.store.notes().map(\.isWaiting) == [false])

    try await mac.syncToIdle()
    if isLocked {
      try await mac.editLocked(id, to: "typed, and on", under: password, at: 3)
    } else {
      try await mac.edit(id, to: "typed, and on", at: 3)
    }
    for device in [mac, phone, mac] { try await device.syncToIdle() }
    for device in [phone, mac] {
      #expect(
        try await device.texts(lockedUnder: password)
          == [isLocked ? "locked: typed, and on" : "typed, and on"])
    }
  }

  /// The row holds no blob of the phone's by then, so the two meet as any two texts.
  @Test func aTextTypedOnElsewhereOverASaveWhoseAnswerWasLostStaysInACopy() async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.write("typed", at: 1)
    await fake.setLoseResponseAfterApply(true)
    _ = await phone.sync.syncNow()
    await fake.setLoseResponseAfterApply(false)
    #expect(await mac.sync.syncNow() == .idle)
    try await mac.edit(id, to: "typed, and on", at: 2)
    for device in [mac, phone, mac] { #expect(await device.sync.syncNow() == .idle) }

    for device in [phone, mac] {
      #expect(try await device.texts() == ["copy: typed, and on", "typed"])
    }
  }

  /// The copy goes up before the note it was made from, whose save then replaces the text the copy holds.
  @Test func aConflictWhoseSyncIsCutAfterItsFirstSaveHasTheCopyOnTheServer() async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.write("first", at: 1)
    #expect(await phone.sync.syncNow() == .idle)
    #expect(await mac.sync.syncNow() == .idle)
    try await phone.edit(id, to: "the phone's", at: 2)
    #expect(await phone.sync.syncNow() == .idle)
    try await mac.edit(id, to: "the Mac's", at: 3)

    // The put that is refused, the copy's put, and then no server
    let puts = await fake.putCalls().count
    await fake.setEditDuringPut { [fake] _ in
      if await fake.putCalls().count == puts + 2 { await fake.setNetworkDown(true) }
    }
    _ = await mac.sync.syncNow()
    await fake.setEditDuringPut(nil)
    try #require(
      await fake.putCalls().count == puts + 2, "the sync was not cut after its first save")
    await fake.setNetworkDown(false)

    #expect(await phone.sync.syncNow() == .idle)
    #expect(try await phone.texts() == ["copy: the phone's", "the phone's"])
    #expect(await mac.sync.syncNow() == .idle)
    #expect(await phone.sync.syncNow() == .idle)
    #expect(try await phone.texts() == ["copy: the phone's", "the Mac's"])
    #expect(try await mac.texts() == ["copy: the phone's", "the Mac's"])
  }

  /// The line that heads the copy, which quotes the note's title, takes it past what a body may have. It may never go up,
  /// so its note does not wait for it: the text it holds stays here, and the sentence says so.
  @Test func aCopyTooLargeForTheServerDoesNotHoldItsNoteBackAndStaysHere() async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.write("first", at: 1)
    for device in [phone, mac] { try await device.syncToIdle() }
    let theirs = String(repeating: "x", count: 3_000_000)
    let ours = String(repeating: "y", count: 200_000)
    try await phone.edit(id, to: theirs, at: 2)
    try await phone.syncToIdle()
    try await mac.edit(id, to: ours, at: 3)

    guard case .failed(let sentence) = await mac.sync.syncNow() else {
      throw DidNot("the server took the copy, which was to be past the bound of a body")
    }
    #expect(sentence.hasPrefix("“Conflicted copy of “yyy"))
    #expect(sentence.hasSuffix(" is too large to sync. Shorten it or split it."))
    let isKept = try await mac.texts() == ["copy: \(theirs)", ours]
    #expect(isKept, "the server's text is not in a copy here")
    try await phone.syncToIdle()
    let isTaken = try await phone.texts() == [ours]
    #expect(isTaken, "the note waited for its copy")
  }

  /// Under a changed password this device seals the text it holds. Another device's edit of the note is newer.
  @Test func aPasswordChangeOverALockedNoteThatAnotherDeviceEditedKeepsTheEdit() async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.writeLocked("secret", under: password, at: 1)
    #expect(await phone.sync.syncNow() == .idle)
    #expect(await mac.sync.syncNow() == .idle)
    try await phone.editLocked(id, to: "secret, edited", under: password, at: 2)
    #expect(await phone.sync.syncNow() == .idle)
    try await mac.changePassword(from: password, to: "changed password 12")

    for device in [mac, phone, mac] {
      #expect(await device.sync.syncNow() == .idle)
    }
    #expect(try await mac.texts(lockedUnder: password) == ["locked: secret, edited"])
    #expect(try await phone.texts(lockedUnder: password) == ["locked: secret, edited"])
  }

  @Test func aPasswordChangeMeetingNoOtherEditReachesTheOtherDevice() async throws {
    let (phone, mac) = try await devices()
    _ = try await phone.writeLocked("secret", under: password, at: 1)
    #expect(await phone.sync.syncNow() == .idle)
    #expect(await mac.sync.syncNow() == .idle)
    try await mac.changePassword(from: password, to: "changed password 12")

    #expect(await mac.sync.syncNow() == .idle)
    #expect(await phone.sync.syncNow() == .idle)
    #expect(try await phone.texts(lockedUnder: "changed password 12") == ["locked: secret"])
    #expect(try await mac.texts(lockedUnder: "changed password 12") == ["locked: secret"])
  }

  /// Each path of the server's, by itself, answers 404.
  @Test(arguments: PathGone.Path.allCases)
  func aServerWithoutAPathEndsTheSyncWithTheSentenceAndTheNotesStand(path: PathGone.Path)
    async throws
  {
    let (phone, mac) = try await devices()
    let id = try await phone.write("typed", at: 1)
    #expect(await phone.sync.syncNow() == .idle)
    #expect(await mac.sync.syncNow() == .idle)
    try await phone.edit(id, to: "typed over", at: 2)
    #expect(await phone.sync.syncNow() == .idle)
    // The push has something to put only on the path it is to fail on: the page is asked for once the pushes landed
    if path == .note { try await mac.edit(id, to: "the Mac's", at: 3) }
    let before = try await mac.store.notes()

    let sync = Sync(
      store: mac.store, api: PathGone(fake, path: path), locale: .init(identifier: "en_US"),
      calendar: .init(identifier: .gregorian), now: { testNow }, masterKey: { [key] in key })
    #expect(
      await sync.syncNow()
        == .failed(
          "Notes couldn't sync. The server and this app are of different versions. Update the older one."
        ))
    #expect(try await mac.store.notes().map(\.content) == before.map(\.content))
    #expect(try await mac.store.notes().map(\.isWaiting) == before.map(\.isWaiting))

    #expect(await mac.sync.syncNow() == .idle, "the server has the path again")
    #expect(
      try await mac.texts() == (path == .note ? ["copy: typed over", "the Mac's"] : ["typed over"]))
  }
}

/// A server that has not the one path.
struct PathGone: NotesAPI {
  enum Path: CaseIterable {
    case keyring, changes, note
  }

  private let server: FakeNotesAPI
  private let path: Path

  init(_ server: FakeNotesAPI, path: Path) {
    (self.server, self.path) = (server, path)
  }

  private func reach(_ asked: Path) throws {
    if asked == path { throw NotesAPIError.otherForm }
  }

  func changes(since: Int) async throws -> ChangesResponse {
    try reach(.changes)
    return try await server.changes(since: since)
  }

  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    try reach(.note)
    return try await server.putNote(
      id: id, base: base, sameAsBase: sameAsBase, content: content, epoch: epoch)
  }

  func keyring() async throws -> KeyringRead {
    try reach(.keyring)
    return try await server.keyring()
  }

  func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
    -> PutKeyringOutcome
  {
    try reach(.keyring)
    return try await server.putKeyring(baseVersion: baseVersion, blob: blob, epoch: epoch)
  }
}

/// What a write made during a request threw, for the test to throw once the request is answered.
private actor FailedDuringTheRequest {
  private var error: (any Error)?

  func catching(_ write: @Sendable () async throws -> Void) async {
    do { try await write() } catch { self.error = self.error ?? error }
  }

  func rethrow() throws {
    if let error { throw error }
  }
}
