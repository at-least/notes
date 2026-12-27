import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

/// A locked note of a form that a later build makes, on a device whose build does not know it: it stays as it came, on the
/// device and on the server, and stands in the way of nothing.
@Suite(.temporaryFolder)
struct LaterLockAcceptanceTests {
  private let key = NotesCrypto.makeMasterKey()
  private let fake = FakeNotesAPI()
  private let password: Password = "lock password 12"
  private let later = LockedNote(bytes: Data([0x05] + (0..<200).map { UInt8($0) }))

  private let anotherLater = LockedNote(bytes: Data([0x05] + (0..<200).map { UInt8(255 - $0) }))

  private func device() async throws -> Device {
    await fake.setKeyring(try makeKeyringData(key: key))
    return try await Device(fake: fake, key: key)
  }

  /// The lock on the server, and a text behind it in the changes.
  private func arriving() async throws -> (device: Device, id: String) {
    let device = try await device()
    let id = testID()
    try await fake.saveElsewhere(id: id, lock: later, key: key)
    let behind = testID()
    await fake.saveElsewhere(
      id: behind, blob: try NotesCrypto.encryptNote("behind it", id: behind, key: key))
    return (device, id)
  }

  @Test func itIsKeptByteForByteAndTheSyncGoesOnAndSendsNothingOfIt() async throws {
    let (device, id) = try await arriving()
    let row = await fake.row(id: id)
    try await device.syncToIdle()

    let note = try #require(try await device.store.note(id: id))
    #expect(note.blob?.bytes == later.bytes)
    #expect(!note.isWaiting)
    #expect(try await device.store.notes().compactMap(\.text) == ["behind it"])
    #expect(throws: NotesCrypto.Error.self) {
      try NotesCrypto.unlockLockedNote(later, password: password)
    }

    _ = try await device.write("typed here", at: 1)
    try await device.syncToIdle()
    try await device.syncToIdle()
    #expect(await fake.putCalls().contains(id) == false)
    #expect(await fake.row(id: id) == row)
  }

  /// The file as a build that knows the form may have left it.
  @Test func aStoreThatHoldsOneAtItsStartOpensListsItAndSyncs() async throws {
    await fake.setKeyring(try makeKeyringData(key: key))
    let path = try tempStoreURL("holds-a-later-lock")
    let id = testID()
    let before = try await openStore(at: path)
    try await before.createNote(id: id, text: "secret", now: 1)
    try await lockNote(before, id, blob: later, now: 2)
    await closeAndSeeItClosed(before)

    let store = try await openStore(at: path)
    #expect(try await store.notes().map(\.content) == [.locked(later)])
    #expect(try await store.lockedNoteIDs() == [id])
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let device = Device(
      store: store,
      sync: Sync(
        store: store, api: fake, locale: Locale(identifier: "en_US"), calendar: calendar,
        now: { testNow }, masterKey: { [key] in key }))
    try await device.syncToIdle()
    #expect(try await fake.lock(id: id, key: key) == later, "the lock went up with other bytes")
    #expect(try await store.note(id: id)?.isWaiting == false)
  }

  @Test func aDeleteOfItReachesTheServerAndAnUndoBringsItBackAsItWas() async throws {
    let (device, id) = try await arriving()
    try await device.syncToIdle()
    let deleted = try await device.delete(id, at: 5)
    try await device.syncToIdle()
    #expect(await fake.row(id: id)?.isDeleted == true)
    #expect(try await device.store.note(id: id) == nil)

    try await device.undo(deleted)
    try await device.syncToIdle()
    #expect(try await device.store.note(id: id)?.blob == later)
    #expect(try await fake.lock(id: id, key: key) == later)
  }

  /// What was typed or locked here meanwhile goes up beside it.
  @Test(arguments: [false, true])
  func anUnsentEditThatMeetsItGoesIntoACopyAndTheServersStays(isLocked: Bool) async throws {
    let device = try await device()
    let id = try await device.write("secret", at: 1)
    if isLocked { try await device.lock(id, under: password, at: 2) }
    try await device.syncToIdle()
    try await fake.saveElsewhere(id: id, lock: later, key: key)
    let row = await fake.row(id: id)
    if isLocked {
      try await device.editLocked(id, to: "typed", under: password, at: 3)
    } else {
      try await device.edit(id, to: "typed", at: 3)
    }
    try await device.syncToIdle()

    #expect(await fake.row(id: id) == row, "the server's lock was replaced")
    #expect(try await device.store.note(id: id)?.blob == later)
    let copies = try await device.store.notes().filter { $0.id != id }
    let copy = try #require(copies.first)
    #expect(copies.count == 1)
    #expect(!copy.isWaiting)
    if isLocked {
      let blob = try #require(copy.blob)
      #expect(blob.isConflictCopy)
      #expect(try NotesCrypto.unlockLockedNote(blob, password: password).text == "typed")
    } else {
      #expect(copy.text?.hasSuffix("\n\ntyped") == true)
    }
  }

  /// A restore takes no note of a device's away, and this one goes back with the bytes it has.
  @Test func aServerThatLostItIsGivenItBackAsItWas() async throws {
    let device = try await device()
    let copy = await fake.copy()
    let id = testID()
    try await fake.saveElsewhere(id: id, lock: later, key: key)
    try await device.syncToIdle()
    await fake.restore(copy)
    try await device.syncToIdle()
    #expect(try await fake.lock(id: id, key: key) == later)
    #expect(try await device.store.note(id: id)?.blob == later)
  }

  @Test func aLockWhoseEnvelopeDoesNotOpenEndsTheSyncAndIsNotWritten() async throws {
    let device = try await device()
    let id = testID()
    try await fake.saveElsewhere(id: id, lock: later, key: NotesCrypto.makeMasterKey())
    guard case .failed(let sentence) = await device.sync.syncNow() else {
      throw DidNot("the sync took a lock that the key does not open")
    }
    #expect(sentence.contains("couldn't be decrypted"))
    #expect(try await device.store.notes() == [])
  }

  /// No form says that there is none: such a blob holds no note.
  @Test func aLockWhoseEnvelopeHoldsNothingEndsTheSyncAsOneThatDoesNotOpenAndIsNotWritten()
    async throws
  {
    let device = try await device()
    let id = testID()
    try await fake.saveElsewhere(id: id, lock: LockedNote(bytes: Data()), key: key)
    let end = await device.sync.syncNow()
    #expect(try await device.store.notes() == [])
    guard case .failed(let sentence) = end else {
      throw DidNot("the sync took a lock of no bytes")
    }
    #expect(sentence.contains("couldn't be decrypted"))
  }

  enum WaitingHere: CaseIterable {
    case afterAnUndoneDelete
    case asTheServerLostIt
  }

  enum MetOnTheServer: CaseIterable {
    case aText, aLockOfAKnownForm, anotherLockOfALaterForm
  }

  /// A known content that it meets goes into a copy and it goes back on the server, as any lock that waits here. Of two that
  /// this build cannot read the server's stands.
  @Test(arguments: WaitingHere.allCases, MetOnTheServer.allCases)
  func oneThatWaitsHereAndMeetsAnotherContentLosesNeither(
    _ waiting: WaitingHere, met: MetOnTheServer
  ) async throws {
    let device = try await device()
    let copy = await fake.copy()
    let id = testID()
    try await fake.saveElsewhere(id: id, lock: later, key: key)
    try await device.syncToIdle()
    switch waiting {
    case .afterAnUndoneDelete: try await device.undo(try await device.delete(id, at: 5))
    case .asTheServerLostIt:
      await fake.restore(copy)
      // Its walk finds the note lost, and nothing goes up before the other device's save
      await fake.beforePut(1) { [fake, key] in await self.save(met, over: id, on: fake, key: key) }
    }
    if waiting == .afterAnUndoneDelete { await save(met, over: id, on: fake, key: key) }
    try await device.syncToIdle()
    try await device.syncToIdle()

    let others = try await device.store.notes().filter { $0.id != id }
    let other = try #require(others.first, "one of the two is gone")
    #expect(others.count == 1)
    let stands = met == .anotherLockOfALaterForm ? anotherLater : later
    #expect(try await device.store.note(id: id)?.blob == stands)
    #expect(try await fake.lock(id: id, key: key) == stands)
    switch met {
    case .aText: #expect(other.text?.hasSuffix("\n\ntheirs") == true)
    case .aLockOfAKnownForm:
      let blob = try #require(other.blob)
      #expect(blob.isConflictCopy)
      #expect(try NotesCrypto.unlockLockedNote(blob, password: password).text == "theirs")
    case .anotherLockOfALaterForm: #expect(other.blob == later)
    }
    #expect(await fake.row(id: other.id) != nil, "the copy did not go up")
    #expect(try await device.store.notes().allSatisfy { !$0.isWaiting })
  }

  private func save(
    _ met: MetOnTheServer, over id: String, on fake: FakeNotesAPI, key: SymmetricKey
  ) async {
    do {
      switch met {
      case .aText:
        await fake.saveElsewhere(
          id: id, blob: try NotesCrypto.encryptNote("theirs", id: id, key: key))
      case .aLockOfAKnownForm:
        try await fake.saveElsewhere(
          id: id, lock: try makeLockedNote("theirs", password: password).blob, key: key)
      case .anotherLockOfALaterForm:
        try await fake.saveElsewhere(id: id, lock: anotherLater, key: key)
      }
    } catch {
      Issue.record("the other device's save was not made: \(error)")
    }
  }
}
