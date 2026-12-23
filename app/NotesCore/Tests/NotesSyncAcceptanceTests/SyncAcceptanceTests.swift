import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Synchronization
import Testing

@Test(.temporaryFolder) func offlineEditsQueueAndUploadInOneSync() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  await fake.setNetworkDown(true)
  // Fixed ids so the push order (oldest edit first) differs from the id order.
  let first = "zzz-oldest-edit"
  let second = "aaa-newest-edit"
  try await store.createNote(id: first, text: "first", now: 1)
  try await store.createNote(id: second, text: "second", now: 2)

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.notes().allSatisfy(\.isDirty))
  #expect(await fake.putCalls().isEmpty)

  await fake.setNetworkDown(false)
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == [first, second])
  #expect(try await store.notes().allSatisfy { !$0.isDirty })
  for (id, text) in [(first, "first"), (second, "second")] {
    let row = try #require(await fake.row(id: id))
    let uploaded = try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key)
    #expect(uploaded == text)
  }
}

@Test(.temporaryFolder) func pagingWalksEveryPage() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  await fake.setMaxPageSize(2)
  let (store, sync) = try await makeClient(fake: fake, key: key)

  var ids: [String] = []
  for index in 0..<5 {
    let id = testID()
    ids.append(id)
    await fake.overwriteRow(
      id: id, version: 1, deleted: false,
      blob: try NotesCrypto.encryptNote("note \(index)", id: id, key: key))
  }

  #expect(await sync.syncNow() == .idle)
  let texts = try await store.notes().compactMap(\.text).sorted()
  #expect(texts == (0..<5).map { "note \($0)" })
  #expect(await fake.changeCalls() == [0, 2, 4])
}

@Test(.temporaryFolder) func aReopenedStoreDoesNotRepullRowsItsResumePointAlreadyCovers()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  await fake.setMaxPageSize(2)
  let path = try tempStoreURL("resume-point-advance")

  let first = try await openStore(at: path)
  let firstSync = Sync(
    store: first, api: fake, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
    now: { testNow },
    masterKey: { key })
  for index in 0..<3 {
    let id = testID()
    await fake.overwriteRow(
      id: id, version: 1, deleted: false,
      blob: try NotesCrypto.encryptNote("note \(index)", id: id, key: key))
  }
  #expect(await firstSync.syncNow() == .idle)
  #expect(await fake.changeCalls() == [0, 2])

  let reopened = try await openStore(at: path)
  let reopenedSync = Sync(
    store: reopened, api: fake, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
    now: { testNow },
    masterKey: { key })
  #expect(await reopenedSync.syncNow() == .idle)
  #expect(await fake.changeCalls() == [0, 2, 3])
  #expect(try await reopened.notes().count == 3)
}

@Test(.temporaryFolder) func neverUploadedDeletedNoteSendsNothing() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "temp", now: 1)
  _ = try #require(try await store.deleteNote(id: id, now: 2))
  #expect(try await store.note(id: id) == nil)

  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls().isEmpty)
}

@Test(.temporaryFolder) func tombstoneDeleteRemovesRowAfterAcceptedPush() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "original", now: 1)
  #expect(await sync.syncNow() == .idle)
  _ = try #require(try await store.deleteNote(id: id, now: 2))

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  let row = try #require(await fake.row(id: id))
  #expect(row.isDeleted)
  #expect(row.blob == nil)
}

@Test(.temporaryFolder) func discardingAnEmptyNoteNeverUploadedRemovesTheRowAndSendsNothing()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "", now: 1)
  #expect(try await store.discardEmptyNote(id: id, now: 2))
  #expect(try await store.note(id: id) == nil)
  #expect(try await !store.discardEmptyNote(id: id, now: 3))

  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls().isEmpty)
}

@Test(.temporaryFolder) func discardingAnUploadedEmptyNoteLeavesATombstoneTheNextSyncPushes()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "", now: 1)
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.row(id: id) != nil)

  #expect(try await store.discardEmptyNote(id: id, now: 2))
  #expect(try await store.notes().isEmpty)
  #expect(try await !store.discardEmptyNote(id: id, now: 3))

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  let row = try #require(await fake.row(id: id))
  #expect(row.isDeleted)
  #expect(row.blob == nil)
}

@Test(.temporaryFolder) func discardingWritesNothingForANoteWithText() async throws {
  let store = try await openStore(at: tempStoreURL("discard-text"))
  let id = testID()
  try await store.createNote(id: id, text: "kept", now: 1)
  #expect(try await !store.discardEmptyNote(id: id, now: 2))
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "kept")
  #expect(note.updatedAt == 1)
}

@Test(.temporaryFolder) func discardingWritesNothingForALockedNote() async throws {
  let store = try await openStore(at: tempStoreURL("discard-locked"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 100)
  let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 200)

  #expect(try await !store.discardEmptyNote(id: id, now: 300))
  let note = try #require(try await store.note(id: id))
  #expect(note.isLocked)
  #expect(note.blob == blob)
  #expect(note.updatedAt == 200)
}

@Test(.temporaryFolder) func aDeleteRacingAServerDeleteRemovesTheLocalRow() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "original", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.overwriteRow(id: id, version: 2, deleted: true, blob: nil)
  _ = try #require(try await store.deleteNote(id: id, now: 2))

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  #expect(await fake.row(id: id)?.isDeleted == true)
  #expect(await fake.row(id: id)?.version == 2)
}

@Test(.temporaryFolder) func changedKeyIDStopsSyncAndAsksToUnlock() async throws {
  let keychainKey = NotesCrypto.makeMasterKey()
  let currentKey = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: currentKey))
  let (store, sync) = try await makeClient(fake: fake, key: keychainKey)

  let id = testID()
  try await store.createNote(id: id, text: "typed offline", now: 1)

  #expect(await sync.syncNow() == .needsUnlock)
  #expect(await fake.putCalls().isEmpty)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "typed offline")
  #expect(note.isDirty)
}

@Test(.temporaryFolder) func anUnreadableKeyringStopsTheSyncWithItsOwnMessage() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(Data("not a keyring".utf8))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "stays dirty", now: 1)

  let sentence =
    "The server's password record is damaged. "
    + "Notes can't sync, lock, unlock or change a password until it is repaired."
  #expect(await sync.syncNow() == .failed(sentence))
  #expect(await fake.putCalls().isEmpty)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "stays dirty")
  #expect(note.isDirty)
}

@Test(.temporaryFolder) func aKeychainReadThatFailsStopsTheSyncWithItsOwnMessage() async throws {
  let fake = FakeNotesAPI(epoch: "epoch-1")
  let store = try await openStore(at: tempStoreURL("keychain-unreadable"))
  let sync = Sync(
    store: store, api: fake, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
    now: { testNow },
    masterKey: { () throws(KeychainReadFailure) -> SymmetricKey? in
      throw KeychainReadFailure.unreadable
    })
  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)

  #expect(
    await sync.syncNow()
      == .failed(
        "Notes can't read its key in the Keychain. Unlock the device. Notes will try again."))
  #expect(await fake.changeCalls().isEmpty)
}

@Test(.temporaryFolder) func anEditOfAnOpenLockedNoteWhoseRowMovedWritesNothingAndTheBlobStands()
  async throws
{
  let store = try await openStore(at: tempStoreURL("text-on-locked"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 100)
  let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 200)

  #expect(
    try await store.writeEdit(
      id: id, text: "typed over the lock", typedOver: "secret", ifRowIsLost: .dropsTheEdit,
      now: 300, timeZone: .gmt) == .notWritten(.locked))
  #expect(try await store.notes().count == 1)
  let note = try #require(try await store.note(id: id))
  #expect(note.isLocked)
  #expect(note.text == nil)
  #expect(note.blob == blob)
  #expect(note.updatedAt == 200)
}

@Test(.temporaryFolder) func sealingAPlainNoteSealsTheTextTheRowHoldsWhenItRuns() async throws {
  let store = try await openStore(at: tempStoreURL("seal-latest"))
  let id = testID()
  try await store.createNote(id: id, text: "first", now: 1)
  let key = try makeLockedNoteData("", id: id, password: "lock password 12").key
  try await editNote(store, id, to: "typed since", now: 2)

  #expect(
    try await store.sealPlainNote(id: id, now: 3) { try NotesCrypto.sealLockedNote($0, key: key) }
      .isSealed)
  let note = try #require(try await store.note(id: id))
  #expect(note.isLocked)
  #expect(note.text == nil)
  #expect(note.isDirty)
  #expect(note.updatedAt == 3)
  let blob = try #require(note.blob)
  #expect(
    try NotesCrypto.unlockLockedNote(blob, id: id, password: "lock password 12").text
      == "typed since")
}

@Test(.temporaryFolder) func sealingSealsNothingOnALockedRowATombstoneOrAMissingRow() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)
  let locked = testID()
  let deleted = testID()
  try await store.createNote(id: locked, text: "secret", now: 1)
  try await store.createNote(id: deleted, text: "going", now: 1)
  let (blob, noteKey) = try makeLockedNoteData("secret", id: locked, password: "lock password 12")
  try await lockNote(store, locked, blob: blob, now: 2)
  // Uploaded first, so its delete leaves a tombstone.
  #expect(await sync.syncNow() == .idle)
  _ = try #require(try await store.deleteNote(id: deleted, now: 3))

  for id in [locked, deleted, testID()] {
    #expect(
      try await !store.sealPlainNote(id: id, now: 4) { text in
        Issue.record("the seal was handed \(text) for a row that is no plain note")
        return try NotesCrypto.sealLockedNote(text, key: noteKey)
      }.isSealed)
  }
  #expect(try await store.note(id: locked)?.blob == blob)
  #expect(try await store.note(id: locked)?.updatedAt == 2)
  #expect(try await store.notes().map(\.id) == [locked])
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: deleted) == nil)
  #expect(await fake.row(id: deleted)?.isDeleted == true)
}

@Test(.temporaryFolder) func deletingALockedNoteSendsABloblessTombstone() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  #expect(await sync.syncNow() == .idle)
  let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 2)
  _ = try #require(try await store.deleteNote(id: id, now: 3))

  #expect(await sync.syncNow() == .idle)
  let row = try #require(await fake.row(id: id))
  #expect(row.isDeleted)
  #expect(row.blob == nil)
  #expect(try await store.note(id: id) == nil)
}

@Test(.temporaryFolder) func aLockedBlobTheServerAlreadyHoldsIsAcceptedAfterALostResponse()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  #expect(await sync.syncNow() == .idle)
  let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 2)
  await fake.setLoseResponseAfterApply(true)
  #expect(await sync.syncNow() == .idle)
  await fake.setLoseResponseAfterApply(false)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(!note.isDirty)
  #expect(note.blob == blob)
  let row = try #require(await fake.row(id: id))
  #expect(row.version == 2)
  #expect(row.blob == blob)
  #expect(try await store.notes().count == 1)
}

@Test(.temporaryFolder) func restoreOfALockedNoteKeepsTheLockedPairingAndReuploadsTheBlob()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  #expect(await sync.syncNow() == .idle)
  let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 2)
  let captured = try #require(try await store.note(id: id))
  _ = try #require(try await store.deleteNote(id: id, now: 3))
  try await store.restore(captured)

  let restored = try #require(try await store.note(id: id))
  #expect(restored.isLocked)
  #expect(restored.text == nil)
  #expect(restored.blob == blob)
  #expect(restored.isDirty)

  #expect(await sync.syncNow() == .idle)
  let row = try #require(await fake.row(id: id))
  #expect(row.blob == blob)
  #expect(try await store.notes().count == 1)
}

@Test(.temporaryFolder) func storeListsNewestFirst() async throws {
  let store = try await openStore(at: tempStoreURL("order"))
  let a = testID()
  let b = testID()
  try await store.createNote(id: a, text: "older", now: 100)
  try await store.createNote(id: b, text: "newer", now: 200)
  #expect(try await store.notes().map(\.id) == [b, a])
}

@Test(.temporaryFolder) func notesThatShareAnEditTimeListAndUploadByTheirId() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)
  try await store.createNote(id: "zebra", text: "zebra", now: 1)
  try await store.createNote(id: "apple", text: "apple", now: 1)

  // Created zebra first, so an order by insertion would give it first in both.
  #expect(try await store.notes().map(\.id) == ["apple", "zebra"])
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == ["apple", "zebra"])
}

@Test(.temporaryFolder) func syncWithoutAUsableKeyStopsBeforeAnyRequest() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()

  let lockedStore = try await openStore(at: tempStoreURL("locked"))
  let locked = Sync(
    store: lockedStore, api: fake, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
    now: { testNow },
    masterKey: { nil })
  #expect(await locked.syncNow() == .needsUnlock)
  #expect(await fake.changeCalls().isEmpty)

  let noKeyring = FakeNotesAPI(epoch: "epoch-1")
  let freshStore = try await openStore(at: tempStoreURL("fresh-server"))
  let fresh = Sync(
    store: freshStore, api: noKeyring, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
    now: { testNow },
    masterKey: { key })
  #expect(await fresh.syncNow() == .needsUnlock)
  #expect(await noKeyring.changeCalls().isEmpty)
}

private actor Arrival {
  private var arrived = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func send() {
    arrived = true
    for waiter in waiters { waiter.resume() }
    waiters = []
  }

  func wait() async {
    guard !arrived else { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  func giveUp(after seconds: Double) {
    Task {
      try? await Task.sleep(for: .seconds(seconds))
      send()
    }
  }
}

private struct SecondCallerRun {
  let held: String
  let late: String
  let statuses: (SyncStatus, SyncStatus)
  let fake: FakeNotesAPI
  let store: LocalStore
}

/// A try where the second caller ran after the held sync had ended exercised nothing: the first status is idle.
private func aSecondCallerDuringAHeldSync() async throws -> SecondCallerRun? {
  for _ in 0..<3 {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let gate = ChangesGate()
    let arrival = Arrival()
    await arrival.giveUp(after: 10)
    await fake.setChangesWait {
      await arrival.send()
      await gate.wait()
    }
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let held = testID()
    try await store.createNote(id: held, text: "held", now: 1)
    let late = testID()
    await fake.setPutError(id: late, error: .tooLarge)

    let first = Task { await sync.syncNow() }
    await arrival.wait()
    try await store.createNote(id: late, text: "typed during the sync", now: 2)
    let second = Task { await sync.syncNow() }
    await gate.release()
    let statuses = (await first.value, await second.value)
    guard statuses.0 != .idle else { continue }
    return SecondCallerRun(held: held, late: late, statuses: statuses, fake: fake, store: store)
  }
  return nil
}

private func requireASecondCallerDuringAHeldSync() async throws -> SecondCallerRun {
  try #require(
    await aSecondCallerDuringAHeldSync(),
    "in 3 tries no second caller reached the sync while it was held (or the sync never asked for its first page)"
  )
}

@Test(.temporaryFolder) func aSecondSyncWhileOneRunsWaitsForItAndOneMoreRuns() async throws {
  let run = try await requireASecondCallerDuringAHeldSync()

  #expect(await run.fake.changeCalls() == [0, 1])
  #expect(await run.fake.putCalls() == [run.held, run.late])
  #expect(try await #require(try run.store.note(id: run.held)).isDirty == false)
}

@Test(.temporaryFolder) func aWaitingCallerGetsTheStatusOfTheSyncThatRanForIt() async throws {
  let run = try await requireASecondCallerDuringAHeldSync()

  let refusal = "“typed during the sync” is too large to sync. Shorten it or split it."
  #expect(run.statuses.0 == .failed(refusal))
  #expect(run.statuses.1 == .failed(refusal))
}

@Test(.temporaryFolder) func rejectedNoteMarksFailedAndOthersStillUpload() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let tooLargeID = testID()
  let badRequestID = testID()
  try await store.createNote(id: tooLargeID, text: "too large", now: 1)
  try await store.createNote(id: badRequestID, text: "bad request", now: 2)

  await fake.setPutError(id: tooLargeID, error: .tooLarge)
  #expect(
    await sync.syncNow() == .failed("“too large” is too large to sync. Shorten it or split it."))
  #expect(try #require(try await store.note(id: tooLargeID)).isDirty)
  let badRow = try #require(await fake.row(id: badRequestID))
  #expect(
    try NotesCrypto.decryptNote(try #require(badRow.blob), id: badRequestID, key: key)
      == "bad request")

  await fake.setPutError(id: tooLargeID, error: nil)
  try await editNote(store, badRequestID, to: "bad request v2", now: 3)
  await fake.setPutError(id: badRequestID, error: .badRequest)
  #expect(
    await sync.syncNow()
      == .failed("“bad request v2” couldn't sync. Copy its text into a new note."))
  #expect(try #require(try await store.note(id: badRequestID)).isDirty)
  let largeRow = try #require(await fake.row(id: tooLargeID))
  #expect(
    try NotesCrypto.decryptNote(try #require(largeRow.blob), id: tooLargeID, key: key)
      == "too large")

  await fake.setPutError(id: badRequestID, error: nil)
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.notes().allSatisfy { !$0.isDirty })
}

@Test(.temporaryFolder) func aTooLargeAndABadRequestNoteNameTheTooLargeOne() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let badRequestID = testID()
  let tooLargeID = testID()
  try await store.createNote(id: badRequestID, text: "bad request", now: 1)
  try await store.createNote(id: tooLargeID, text: "too large", now: 2)
  await fake.setPutError(id: badRequestID, error: .badRequest)
  await fake.setPutError(id: tooLargeID, error: .tooLarge)

  #expect(
    await sync.syncNow() == .failed("“too large” is too large to sync. Shorten it or split it."))
  #expect(try #require(try await store.note(id: badRequestID)).isDirty)
  #expect(try #require(try await store.note(id: tooLargeID)).isDirty)
}

@Test(.temporaryFolder) func aServerErrorDuringPushReportsTheServerProblem() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "queued", now: 1)
  await fake.setPutError(id: id, error: .serverError(500))

  #expect(
    await sync.syncNow()
      == .retrying("Notes couldn't sync. The server had a problem. It will try again."))
  #expect(try #require(try await store.note(id: id)).isDirty)

  await fake.setPutError(id: id, error: nil)
  #expect(await sync.syncNow() == .idle)
}

@Test(.temporaryFolder) func pulledDeleteRemovesTheLocalRow() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "original", now: 1)
  #expect(await sync.syncNow() == .idle)

  await fake.overwriteRow(id: id, version: 2, deleted: true, blob: nil)
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  #expect(await fake.putCalls() == [id])
}

@Test(.temporaryFolder) func editAfterARebasedPushStaysDirty() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  #expect(await sync.syncNow() == .idle)
  let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
  await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
  #expect(await sync.syncNow() == .idle)

  try await editNote(store, id, to: "v3", now: 2)
  #expect(await sync.syncNow() == .idle)
  try await editNote(store, id, to: "v4", now: 3)
  #expect(await sync.syncNow() == .idle)
  let row = try #require(await fake.row(id: id))
  #expect(row.version == 4)
  #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "v4")
}

@Test(.temporaryFolder) func lockedPushUploadsTheStoredBlobVerbatim() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  #expect(await sync.syncNow() == .idle)
  let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 2)

  #expect(await sync.syncNow() == .idle)
  let row = try #require(await fake.row(id: id))
  #expect(row.blob == blob)
  #expect(
    try NotesCrypto.unlockLockedNote(try #require(row.blob), id: id, password: "lock password 12")
      .text == "secret")
  let note = try #require(try await store.note(id: id))
  #expect(!note.isDirty)
}

@Test(.temporaryFolder) func theDevicesOwnUploadKeepsItsEditTime() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 5)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(!note.isDirty)
  #expect(note.updatedAt == 5)
  let row = try #require(await fake.row(id: id))
  #expect(row.updatedAt != 5)
}

@Test(.temporaryFolder) func aPageThatNeverAdvancesEndsTheSyncAsAServerProblem() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  await fake.setMaxPageSize(0)
  let (_, sync) = try await makeClient(fake: fake, key: key)

  #expect(
    await sync.syncNow()
      == .retrying("Notes couldn't sync. The server had a problem. It will try again."))
  #expect(await fake.changeCalls() == [0])
}

/// The pull is held at its second page, so its first is written and no reader of the store was told.
@Test(.temporaryFolder)
func anEditTypedOverTheTextAPullHasReplacedReachesEveryDeviceWithTheTextItReplaced()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (mac, macSync) = try await makeClient(fake: fake, key: key)
  let (phone, phoneSync) = try await makeClient(fake: fake, key: key)
  let id = testID()
  try await mac.createNote(id: id, text: "A", now: 1)
  #expect(await macSync.syncNow() == .idle)
  #expect(await phoneSync.syncNow() == .idle)
  try await editNote(phone, id, to: "A, phone", now: 2)
  try await phone.createNote(id: testID(), text: "the row behind it", now: 3)
  #expect(await phoneSync.syncNow() == .idle)
  await fake.setMaxPageSize(1)
  let arrived = ChangesGate()
  let gate = ChangesGate()
  let pagesAsked = await fake.changeCalls().count
  await fake.setChangesWait {
    guard await fake.changeCalls().count == pagesAsked + 2 else { return }
    await arrived.release()
    await gate.wait()
  }

  let held = Task { await macSync.syncNow() }
  await arrived.wait()
  try #require(try await mac.note(id: id)?.text == "A, phone", "the first page is not written")
  _ = try await mac.writeEdit(
    id: id, text: "Ax", typedOver: "A", ifRowIsLost: .dropsTheEdit, now: 4, timeZone: .gmt)
  await gate.release()
  #expect(await held.value == .idle)
  #expect(await macSync.syncNow() == .idle)
  #expect(await phoneSync.syncNow() == .idle)

  for store in [mac, phone] {
    #expect(try await store.note(id: id)?.text == "Ax")
    let others = try await store.notes().compactMap(\.text).filter { $0 != "Ax" }
    #expect(
      others.filter { $0.hasPrefix("Conflicted copy of “Ax”, ") && $0.hasSuffix("\n\nA, phone") }
        .count == 1, "no copy holds the text the pull brought: \(others)")
    #expect(others.count == 2)
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
  }
}

/// Two devices that hold one note "A".
private func twoDevicesWithANote(_ id: String) async throws -> (
  fake: FakeNotesAPI, mac: (store: LocalStore, sync: Sync), phone: (store: LocalStore, sync: Sync)
) {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let mac = try await makeClient(fake: fake, key: key)
  let phone = try await makeClient(fake: fake, key: key)
  try await mac.store.createNote(id: id, text: "A", now: 1)
  try #require(await mac.sync.syncNow() == .idle)
  try #require(await phone.sync.syncNow() == .idle)
  return (fake, mac, phone)
}

@Test(.temporaryFolder)
func whatWasTypedIntoANoteAPullLockedReachesEveryDeviceInOneCopyAndTheLockStands() async throws {
  let id = testID()
  let (_, mac, phone) = try await twoDevicesWithANote(id)
  let (blob, _) = try makeLockedNoteData("A, locked", id: id, password: "lock password 12")
  try await lockNote(phone.store, id, blob: blob, now: 2)
  #expect(await phone.sync.syncNow() == .idle)
  #expect(await mac.sync.syncNow() == .idle)
  let locked = try #require(try await mac.store.note(id: id))
  try #require(locked.isLocked, "the pull did not bring the lock")

  var copy: TypedCopy?
  for text in ["Ax", "Axy"] {
    let answer = try await mac.store.writeEdit(
      id: id, text: text, typedOver: "A", ifRowIsLost: .keepsTheEdit(in: copy, bringsBack: true),
      now: 4, timeZone: .gmt)
    let written: TypedCopy = try #require(
      answer.copy, "the edit typed into the locked note ended \(answer)")
    copy = written
  }
  #expect(try await mac.store.note(id: id) == locked, "the edit touched the locked row")
  #expect(await mac.sync.syncNow() == .idle)
  #expect(await phone.sync.syncNow() == .idle)

  for store in [mac.store, phone.store] {
    #expect(try await store.note(id: id)?.blob == blob)
    let others = try await store.notes().compactMap(\.text)
    #expect(others.count == 1, "one spell of typing made \(others)")
    #expect(others.first?.hasPrefix("Conflicted copy of “Axy”, ") == true)
    #expect(others.first?.hasSuffix("\n\nAxy") == true)
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
  }
}

@Test(.temporaryFolder)
func whatWasTypedIntoANoteAnotherDeviceDeletedBringsItBackOnEveryDevice() async throws {
  let id = testID()
  let (fake, mac, phone) = try await twoDevicesWithANote(id)
  _ = try #require(try await phone.store.deleteNote(id: id, now: 2))
  #expect(await phone.sync.syncNow() == .idle)
  #expect(await mac.sync.syncNow() == .idle)
  try #require(try await mac.store.note(id: id) == nil, "the pull did not bring the delete")
  try #require(await fake.row(id: id)?.isDeleted == true)

  #expect(
    try await mac.store.writeEdit(
      id: id, text: "Ax", typedOver: "A", ifRowIsLost: .keepsTheEdit(in: nil, bringsBack: true),
      now: 4, timeZone: .gmt) == .broughtBack)
  #expect(try await mac.store.note(id: id)?.isDirty == true)
  #expect(await mac.sync.syncNow() == .idle)
  #expect(await phone.sync.syncNow() == .idle)
  for store in [mac.store, phone.store] {
    #expect(try await store.notes().map(\.text) == ["Ax"])
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
  }
}

@Test(.temporaryFolder) func anEditThatLeftNoTextBringsNoNoteBackAndMakesOrEmptiesNoCopy()
  async throws
{
  let store = try await openStore(at: tempStoreURL("emptied-note"))
  let (gone, locked) = (testID(), testID())
  func empty(_ id: String, after copy: TypedCopy?) async throws -> EditAnswer {
    try await store.writeEdit(
      id: id, text: "", typedOver: "A", ifRowIsLost: .keepsTheEdit(in: copy, bringsBack: true),
      now: 4, timeZone: .gmt)
  }
  #expect(try await empty(gone, after: nil) == .notWritten(.gone))
  #expect(try await store.notes() == [])

  try await store.createNote(id: locked, text: "A", now: 1)
  let (blob, _) = try makeLockedNoteData("A", id: locked, password: "lock password 12")
  try await lockNote(store, locked, blob: blob, now: 2)
  #expect(try await empty(locked, after: nil) == .notWritten(.locked))
  #expect(try await store.notes().map(\.id) == [locked])
  let typed = try await store.writeEdit(
    id: locked, text: "Ax", typedOver: "A", ifRowIsLost: .keepsTheEdit(in: nil, bringsBack: true),
    now: 3, timeZone: .gmt)
  let copy: TypedCopy = try #require(typed.copy)
  #expect(try await empty(locked, after: copy) == .notWritten(.locked))
  #expect(try await store.note(id: copy.id)?.text?.hasSuffix("\n\nAx") == true)
}

/// The delete waits to upload, or its upload is under way.
@Test(.temporaryFolder, arguments: [false, true])
func whatWasTypedIntoAnUploadedNoteDiscardedAsEmptyBringsItBackOnEveryDevice(isPushing: Bool)
  async throws
{
  let id = testID()
  let (fake, mac, phone) = try await twoDevicesWithANote(id)
  try await editNote(mac.store, id, to: "", now: 2)
  #expect(await mac.sync.syncNow() == .idle)
  try #require(try await mac.store.discardEmptyNote(id: id, now: 3))
  @Sendable func typeOn() async throws {
    let answer = try await mac.store.writeEdit(
      id: id, text: "typed", typedOver: "", ifRowIsLost: .keepsTheEdit(in: nil, bringsBack: true),
      now: 4, timeZone: .gmt)
    try #require(answer == .broughtBack)
  }
  if isPushing {
    await fake.setEditDuringPut { _ in
      do {
        guard try await mac.store.notes().isEmpty else { return }
        try await typeOn()
      } catch {
        Issue.record("the edit during the delete's upload failed: \(error)")
      }
    }
  } else {
    try await typeOn()
  }

  #expect(await mac.sync.syncNow() == .idle)
  #expect(try await mac.store.notes().map(\.text) == ["typed"])
  #expect(await mac.sync.syncNow() == .idle)
  #expect(await phone.sync.syncNow() == .idle)
  for store in [mac.store, phone.store] {
    #expect(try await store.notes().map(\.text) == ["typed"])
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
  }
}

@Test(.temporaryFolder) func anEditMovesTheNoteToTheTopOfTheList() async throws {
  let store = try await openStore(at: tempStoreURL("edit-order"))
  let a = testID()
  let b = testID()
  try await store.createNote(id: a, text: "older", now: 100)
  try await store.createNote(id: b, text: "newer", now: 200)

  try await editNote(store, a, to: "edited", now: 300)

  #expect(try await store.notes().map(\.id) == [a, b])
  #expect(try await store.note(id: a)?.updatedAt == 300)
}

@Test(.temporaryFolder) func aWriteToANoteThatIsGoneOrDeletedWritesNothingAndSaysSo() async throws {
  let store = try await openStore(at: tempStoreURL("missing-note"))
  let gone = testID()
  try await store.createNote(id: gone, text: "temp", now: 1)
  #expect(
    try await store.deleteNote(id: gone, now: 2)?.text == "temp",
    "a delete gave back no note to restore")

  #expect(
    try await store.writeEdit(
      id: gone, text: "typed", typedOver: "temp",
      ifRowIsLost: .keepsTheEdit(in: nil, bringsBack: false), now: 3, timeZone: .gmt)
      == .notWritten(.gone))
  #expect(try await store.deleteNote(id: gone, now: 4) == nil)
  #expect(try await store.note(id: gone) == nil, "a write to a gone note made a row")
}

@Test(.temporaryFolder) func aSecondDeleteOfANoteWaitingToUploadItsDeleteWritesNothing()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)
  let id = testID()
  try await store.createNote(id: id, text: "uploaded", now: 1)
  #expect(await sync.syncNow() == .idle)
  try #require(try await store.deleteNote(id: id, now: 2) != nil)
  let waiting = try #require(try await store.note(id: id))

  #expect(
    try await store.deleteNote(id: id, now: 3) == nil,
    "a delete waiting to upload was deleted again")
  #expect(
    try await store.writeEdit(
      id: id, text: "typed", typedOver: "uploaded",
      ifRowIsLost: .keepsTheEdit(in: nil, bringsBack: false), now: 4, timeZone: .gmt)
      == .notWritten(.deleted))
  #expect(try await store.note(id: id) == waiting, "the second delete wrote the row")
}

@Test(.temporaryFolder) func aNeverUploadedNoteDeletedDuringThePushSendsNothing() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let first = testID()
  let deleted = testID()
  try await store.createNote(id: first, text: "first", now: 1)
  try await store.createNote(id: deleted, text: "temp", now: 2)
  await fake.setEditDuringPut { id in
    guard id == first else { return }
    do {
      _ = try #require(try await store.deleteNote(id: deleted, now: 3))
    } catch {
      Issue.record("the delete during the earlier upload failed: \(error)")
    }
  }

  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == [first])
  #expect(try await store.note(id: deleted) == nil)

  await fake.setEditDuringPut(nil)
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == [first])
}

@Test(.temporaryFolder) func aDeleteDuringItsOwnUploadIsStillUploaded() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  #expect(await sync.syncNow() == .idle)
  let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 2)
  await fake.setEditDuringPut { _ in
    do {
      _ = try #require(try await store.deleteNote(id: id, now: 3))
    } catch {
      Issue.record("the delete during the upload failed: \(error)")
    }
  }

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.notes().isEmpty)
  #expect(try #require(try await store.note(id: id)).isDirty)

  await fake.setEditDuringPut(nil)
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  #expect(await fake.row(id: id)?.isDeleted == true)
}

@Test(.temporaryFolder) func aDeleteDuringTheUploadOfItsOwnEditStillDeletes() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  #expect(await sync.syncNow() == .idle)
  try await editNote(store, id, to: "v2", now: 2)
  await fake.setEditDuringPut { _ in
    do {
      _ = try #require(try await store.deleteNote(id: id, now: 3))
    } catch {
      Issue.record("the delete during the upload failed: \(error)")
    }
  }

  #expect(await sync.syncNow() == .idle)
  await fake.setEditDuringPut(nil)
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  #expect(await fake.row(id: id)?.isDeleted == true)
}

@Test(.temporaryFolder) func aNeverUploadedNoteDeletedDuringItsOwnFirstUploadStaysDeleted()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)
  await fake.setEditDuringPut { _ in
    do {
      _ = try #require(try await store.deleteNote(id: id, now: 2))
    } catch {
      Issue.record("the delete during the first upload failed: \(error)")
    }
  }

  #expect(await sync.syncNow() == .idle)
  await fake.setEditDuringPut(nil)
  #expect(try await store.notes().map(\.id) == [])
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  #expect(await fake.row(id: id)?.isDeleted == true)
}

@Test(.temporaryFolder)
func aNeverUploadedNoteEditedDuringItsFirstUploadThenDeletedIsDeletedOnTheServer()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)
  await fake.setEditDuringPut { _ in
    do {
      try await editNote(store, id, to: "typed during the first upload", now: 2)
    } catch {
      Issue.record("the edit during the first upload failed: \(error)")
    }
  }

  #expect(await sync.syncNow() == .idle)
  await fake.setEditDuringPut(nil)
  _ = try #require(try await store.deleteNote(id: id, now: 3))
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  #expect(await fake.row(id: id)?.isDeleted == true)
}

@Test(.temporaryFolder)
func aNeverUploadedNoteEditedDeletedAndUndoneDuringItsFirstUploadStillUploadsTheEdit()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)
  await fake.setEditDuringPut { _ in
    do {
      try await editNote(store, id, to: "typed during the first upload", now: 2)
      let edited = try #require(try await store.note(id: id))
      _ = try #require(try await store.deleteNote(id: id, now: 3))
      try await store.restore(edited)
    } catch {
      Issue.record("the edit, delete and undo during the first upload failed: \(error)")
    }
  }

  #expect(await sync.syncNow() == .idle)
  await fake.setEditDuringPut(nil)
  #expect(await sync.syncNow() == .idle)
  let row = try #require(await fake.row(id: id))
  #expect(
    try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key)
      == "typed during the first upload")
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "typed during the first upload")
  #expect(note.isDirty == false)
}

@Test(.temporaryFolder) func aLockDuringItsOwnUploadIsStillUploaded() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  #expect(await sync.syncNow() == .idle)
  try await editNote(store, id, to: "secret v2", now: 2)
  let (blob, _) = try makeLockedNoteData("secret v2", id: id, password: "lock password 12")
  await fake.setEditDuringPut { _ in
    do {
      try await lockNote(store, id, blob: blob, now: 3)
    } catch {
      Issue.record("the lock during the upload failed: \(error)")
    }
  }

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.isLocked)
  #expect(note.isDirty)

  await fake.setEditDuringPut(nil)
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.row(id: id)?.blob == blob)
  #expect(try #require(try await store.note(id: id)).isDirty == false)
}

@Test(.temporaryFolder) func aBlobWriteOnATombstoneLandsNothing() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  #expect(await sync.syncNow() == .idle)
  _ = try #require(try await store.deleteNote(id: id, now: 2))
  let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")

  #expect(
    try await store.sealPlainNote(id: id, now: 3) { _ in blob } == .notPlain(locked: nil))

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  #expect(await fake.row(id: id)?.isDeleted == true)
}

@Test(.temporaryFolder) func anUndoAfterTheDeleteUploadedRecreatesTheNoteAndTheNextSyncUploadsIt()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "keep", now: 1)
  #expect(await sync.syncNow() == .idle)
  let captured = try #require(try await store.note(id: id))
  _ = try #require(try await store.deleteNote(id: id, now: 2))
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)

  try await store.restore(captured)
  let restored = try #require(try await store.note(id: id))
  #expect(restored.text == "keep")
  #expect(restored.isDirty)

  #expect(await sync.syncNow() == .idle)
  let row = try #require(await fake.row(id: id))
  #expect(!row.isDeleted)
  #expect(try #require(try await store.note(id: id)).isDirty == false)
}

@Test(.temporaryFolder) func ofTwoTooLargeNotesTheFirstSentIsNamed() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let older = testID()
  let newer = testID()
  try await store.createNote(id: older, text: "older edit", now: 1)
  try await store.createNote(id: newer, text: "newer edit", now: 2)
  await fake.setPutError(id: older, error: .tooLarge)
  await fake.setPutError(id: newer, error: .tooLarge)

  #expect(
    await sync.syncNow() == .failed("“older edit” is too large to sync. Shorten it or split it."))
}

@Test(.temporaryFolder) func ofTwoRejectedNotesTheFirstSentIsNamed() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let older = testID()
  let newer = testID()
  try await store.createNote(id: older, text: "older edit", now: 1)
  try await store.createNote(id: newer, text: "newer edit", now: 2)
  await fake.setPutError(id: older, error: .badRequest)
  await fake.setPutError(id: newer, error: .badRequest)

  #expect(
    await sync.syncNow() == .failed("“older edit” couldn't sync. Copy its text into a new note."))
}

@Test(.temporaryFolder) func aRefusedNoteIsNamedByItsFirstLine() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "title line\n\nthe body", now: 1)
  await fake.setPutError(id: id, error: .tooLarge)

  #expect(
    await sync.syncNow() == .failed("“title line” is too large to sync. Shorten it or split it."))
}

@Test(.temporaryFolder) func aRefusedNoteIsNamedByItsFirstLineThatIsNotBlank() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "   \n\n  title line  \nthe body", now: 1)
  await fake.setPutError(id: id, error: .tooLarge)

  #expect(
    await sync.syncNow() == .failed("“title line” is too large to sync. Shorten it or split it."))
}

@Test(.temporaryFolder) func aNetworkErrorOnOneNotesUploadEndsTheSyncThere() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let first = testID()
  let second = testID()
  try await store.createNote(id: first, text: "first", now: 1)
  try await store.createNote(id: second, text: "second", now: 2)
  await fake.setPutError(id: first, error: .network)

  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == [first])
  #expect(await fake.changeCalls().isEmpty)

  await fake.setPutError(id: first, error: nil)
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == [first, first, second])
}

@Test(.temporaryFolder) func aTextWriteOnATombstoneWritesNothingAndSaysSo() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "going", now: 1)
  #expect(await sync.syncNow() == .idle)
  _ = try #require(try await store.deleteNote(id: id, now: 2))

  #expect(
    try await store.writeEdit(
      id: id, text: "typed over the delete", typedOver: "going",
      ifRowIsLost: .keepsTheEdit(in: nil, bringsBack: false), now: 3, timeZone: .gmt)
      == .notWritten(.deleted))
  #expect(try await store.notes().isEmpty)
  #expect(try #require(try await store.note(id: id)).updatedAt == 2)

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  let row = try #require(await fake.row(id: id))
  #expect(row.isDeleted)
  #expect(row.blob == nil)
}

@Test(.temporaryFolder) func aServerDeleteAtTheNotesOwnVersionStillRemovesTheNote() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.overwriteRow(id: id, version: 1, deleted: true, blob: nil)

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
}

@Test(.temporaryFolder) func aDeleteMadeDuringAFirstUploadKeepsTheEditsPlaceInThePushOrder()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let deleted = testID()
  let other = testID()
  try await store.createNote(id: deleted, text: "typed", now: 10)
  try await store.createNote(id: other, text: "other", now: 20)
  await fake.setEditDuringPut { id in
    guard id == deleted else { return }
    do {
      try await editNote(store, deleted, to: "typed during the upload", now: 11)
      _ = try #require(try await store.deleteNote(id: deleted, now: 12))
    } catch {
      Issue.record("the edit and delete during the first upload failed: \(error)")
    }
  }
  #expect(await sync.syncNow() == .idle)
  await fake.setEditDuringPut(nil)

  try await editNote(store, other, to: "other v2", now: 5)
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == [deleted, other, other, deleted])
  #expect(try await store.note(id: deleted) == nil)
  #expect(await fake.row(id: deleted)?.isDeleted == true)
}

@Test(
  .temporaryFolder,
  arguments: [
    (NotesAPIError.tooLarge, " is too large to sync. Shorten it or split it."),
    (NotesAPIError.badRequest, " couldn't sync. Copy its text into a new note."),
  ])
func aRefusedLockedNoteIsNamedByItsEditTime(refusal: NotesAPIError, rest: String) async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret plans", now: 1)
  let (blob, _) = try makeLockedNoteData("secret plans", id: id, password: "pw")
  try await lockNote(store, id, blob: blob, now: FakeNotesAPI.clockStart)
  await fake.setPutError(id: id, error: refusal)

  #expect(await sync.syncNow() == .failed("A locked note last edited 2 days ago" + rest))
}

@Test(.temporaryFolder) func aRefusedNoteIsNamedAsTheListShowsIt() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "# Trip **plan**\nday one", now: 1)
  await fake.setPutError(id: id, error: .tooLarge)

  #expect(Note.title(of: try #require(try await store.note(id: id)).text) == "Trip plan")
  #expect(
    await sync.syncNow() == .failed("“Trip plan” is too large to sync. Shorten it or split it."))
}

@Test(.temporaryFolder) func aCallerCancelledWhileItsSyncRunsLeavesTheSyncRunningToItsEnd()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let arrived = ChangesGate()
  let gate = ChangesGate()
  await fake.setChangesWait {
    await arrived.release()
    await gate.wait()
  }
  let (store, sync) = try await makeClient(fake: fake, key: key)
  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)

  let caller = Task { await sync.syncNow() }
  await arrived.wait()
  caller.cancel()
  await gate.release()

  #expect(await caller.value == .idle)
  #expect(try #require(try await store.note(id: id)).isDirty == false)
  #expect(await fake.changeCalls() == [0])
}

/// A server that answers every upload's first tries with a conflict naming no row: each answer leaves the note dirty.
private final class ConflictsFirst: NotesAPI {
  private let inner: FakeNotesAPI
  private let conflicts: Int
  private let puts = Mutex(0)

  init(_ inner: FakeNotesAPI, conflicts: Int) {
    self.inner = inner
    self.conflicts = conflicts
  }

  func putCount() -> Int { puts.withLock { $0 } }

  func changes(since: Int) async throws -> ChangesResponse {
    try await inner.changes(since: since)
  }

  func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome {
    let number = puts.withLock {
      $0 += 1
      return $0
    }
    if number <= conflicts { return .conflict(current: nil) }
    return try await inner.putNote(id: id, baseVersion: baseVersion, content: content)
  }

  func keyring() async throws -> KeyringState {
    try await inner.keyring()
  }

  func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
    try await inner.putKeyring(baseVersion: baseVersion, blob: blob)
  }
}

@Test(.temporaryFolder) func aNoteLeftDirtyAgainByTheOnceMoreRunWaitsForTheNextSync() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let api = ConflictsFirst(fake, conflicts: 3)
  let store = try await openStore(at: tempStoreURL("conflicts-first"))
  let sync = Sync(
    store: store, api: api, locale: Locale(identifier: "en_US"), calendar: .current,
    now: { testNow }, masterKey: { key })
  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)

  #expect(await sync.syncNow() == .idle)
  #expect(api.putCount() == 2)
  #expect(try #require(try await store.note(id: id)).isDirty)
}

@Test(.temporaryFolder) func aRefusedNoteWhoseFirstLineReadsBlankIsNamedByTheLineAsWritten()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "[](https://example.com)\nbody", now: 1)
  await fake.setPutError(id: id, error: .tooLarge)

  #expect(
    await sync.syncNow()
      == .failed("“[](https://example.com)” is too large to sync. Shorten it or split it."))
}

@Test(.temporaryFolder) func aPasswordChangesRewrapKeepsEachLockedNotesEditDateAndPlaceInTheList()
  async throws
{
  let store = try await openStore(at: tempStoreURL("rewrap"))
  let older = testID()
  try await store.createNote(id: older, text: "older", now: 1)
  let (blob, _) = try makeLockedNoteData("older", id: older, password: "old password 12")
  try await lockNote(store, older, blob: blob, now: 2)
  let newer = testID()
  try await store.createNote(id: newer, text: "newer", now: 3)
  let (rewrapped, _) = try makeLockedNoteData("older", id: older, password: "new password 12")

  #expect(
    try await store.rewrapLockedBlobs([BlobChange(id: older, expected: blob, blob: rewrapped)]).map(
      \.id) == [
        older
      ])

  let note = try #require(try await store.note(id: older))
  #expect(note.blob == rewrapped)
  #expect(note.updatedAt == 2)
  #expect(note.isDirty)
  #expect(try await store.notes().map(\.id) == [newer, older])
}

@Test(.temporaryFolder) func aLockedBlobReplacedDuringItsOwnUploadStaysDirtyAndGoesUpNext()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let (first, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
  try await lockNote(store, id, blob: first, now: 2)
  #expect(await sync.syncNow() == .idle)
  let (second, _) = try makeLockedNoteData("secret v2", id: id, password: "lock password 12")
  try await setLockedBlob(store, id, from: first, blob: second, now: 3)
  let (third, _) = try makeLockedNoteData("secret v3", id: id, password: "lock password 12")
  await fake.setEditDuringPut { _ in
    do {
      try await setLockedBlob(store, id, from: second, blob: third, now: 4)
    } catch {
      Issue.record("the blob write during the upload failed: \(error)")
    }
  }

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.blob == third)
  #expect(note.isDirty)
  #expect(await fake.row(id: id)?.blob == second)

  await fake.setEditDuringPut(nil)
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.row(id: id)?.blob == third)
  #expect(try #require(try await store.note(id: id)).isDirty == false)
}

@Test(.temporaryFolder) func sealingAPlainNoteWithABlobThatIsNoLockedNotesStopsTheProcess()
  async throws
{
  let path = try tempStoreURL("seal-precondition")
  let ended = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
    [path = path as URL] in
    let store = try await openStoreInExitTest(at: path)
    try await store.createNote(id: "plain", text: "plain", now: 1)
    _ = try await store.sealPlainNote(id: "plain", now: 2) { _ in Data([0x01, 0x02, 0x03]) }
  }
  // The child can fail before it seals anything: its own words say which failure ended it.
  let said = String(decoding: try #require(ended).standardErrorContent, as: UTF8.self)
  #expect(said.contains("without the 0x02 format byte"), "the process ended saying: \(said)")
}

@Test(.temporaryFolder) func aDeleteMeetingAnotherDevicesEditTakesItsTextInOneRun() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  #expect(await sync.syncNow() == .idle)
  let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
  await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
  _ = try #require(try await store.deleteNote(id: id, now: 2))

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id)?.text == "theirs")
  #expect(try #require(try await store.note(id: id)).isDirty == false)
  #expect(await fake.changeCalls().count == 2)
}

@Test(.temporaryFolder) func aDeleteMeetingAnotherDevicesLockTakesTheLockedNoteBackInOneRun()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  #expect(await sync.syncNow() == .idle)
  let (theirs, _) = try makeLockedNoteData("sealed elsewhere", id: id, password: "lock password 12")
  await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
  _ = try #require(try await store.deleteNote(id: id, now: 2))

  #expect(await sync.syncNow() == .idle)
  #expect(
    await fake.row(id: id)?.isDeleted == false,
    "the delete went up over the other device's locked note")
  #expect(await fake.row(id: id)?.blob == theirs)
  let note = try #require(
    try await store.note(id: id), "the note the other device locked left this device")
  #expect(note.blob == theirs)
  #expect(note.isDirty == false)
  #expect(await fake.changeCalls().count == 2)
}

@Test(.temporaryFolder) func aNoteIDWithCapitalsIsRefusedWhereTheNoteIsMade() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  await #expect(throws: NoteIDNotLowercase(id: "0B79EC50-1111-4FBD-8654-4566A6B1A111")) {
    try await store.createNote(id: "0B79EC50-1111-4FBD-8654-4566A6B1A111", text: "typed", now: 1)
  }
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.notes().isEmpty)
  #expect(await fake.putCalls().isEmpty)
}

@Test(.temporaryFolder) func aPulledRowUnderAnIDWithCapitalsIsNotStored() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)
  let id = "0B79EC50-1111-4FBD-8654-4566A6B1A111"
  await fake.overwriteRow(
    id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("x", id: id, key: key))

  _ = await sync.syncNow()
  #expect(try await store.notes().isEmpty, "a row under \(id) was stored")
}
