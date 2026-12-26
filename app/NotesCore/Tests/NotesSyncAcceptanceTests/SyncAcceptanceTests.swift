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
  let first = "ffffffff-0000-4000-8000-000000000000"
  let second = "00000000-0000-4000-8000-000000000000"
  try await store.createNote(id: first, text: "first", now: 1)
  try await store.createNote(id: second, text: "second", now: 2)

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.notes().allSatisfy(\.isWaiting))
  #expect(await fake.putCalls().isEmpty)

  await fake.setNetworkDown(false)
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == [first, second])
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })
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
    await fake.saveElsewhere(
      id: id, blob: try NotesCrypto.encryptNote("note \(index)", id: id, key: key))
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
    await fake.saveElsewhere(
      id: id, blob: try NotesCrypto.encryptNote("note \(index)", id: id, key: key))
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
  _ = try #require(try await deleteNote(store, id, now: 2))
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
  _ = try #require(try await deleteNote(store, id, now: 2))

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
  let (blob, _) = try makeLockedNote("secret", password: "lock password 12")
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
  await fake.saveElsewhere(id: id, blob: nil)
  _ = try #require(try await deleteNote(store, id, now: 2))

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  #expect(await fake.row(id: id)?.isDeleted == true)
  #expect(await fake.row(id: id)?.saveNumber == 2)
}

@Test(.temporaryFolder) func aKeyringOfAnotherKeyStopsTheSyncAndAsksForNoPassword() async throws {
  let keychainKey = NotesCrypto.makeMasterKey()
  let currentKey = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: currentKey))
  let (store, sync) = try await makeClient(fake: fake, key: keychainKey)

  let id = testID()
  try await store.createNote(id: id, text: "typed offline", now: 1)

  #expect(await sync.syncNow() == .serverWithoutTheNotes(.anotherKeyring))
  #expect(await fake.putCalls().isEmpty)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "typed offline")
  #expect(note.isWaiting)
}

@Test(.temporaryFolder) func anUnreadableKeyringStopsTheSyncWithItsOwnMessage() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(Data("not a keyring".utf8))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "still waits", now: 1)

  let sentence =
    "The server's password record is damaged. "
    + "Notes can't sync, lock, unlock or change a password until it is repaired."
  #expect(await sync.syncNow() == .failed(sentence))
  #expect(await fake.putCalls().isEmpty)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "still waits")
  #expect(note.isWaiting)
}

@Test(.temporaryFolder) func aKeychainReadThatFailsStopsTheSyncWithItsOwnMessage() async throws {
  let fake = FakeNotesAPI()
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

@Test(.temporaryFolder) func sealingAPlainNoteSealsTheTextTheRowHoldsWhenItRuns() async throws {
  let store = try await openStore(at: tempStoreURL("seal-latest"))
  let id = testID()
  try await store.createNote(id: id, text: "first", now: 1)
  let key = try makeLockedNote("", password: "lock password 12").key
  try await editNote(store, id, to: "typed since", now: 2)

  #expect(
    try await store.sealPlainNote(id: id, now: 3) { try NotesCrypto.sealLockedNote($0, key: key) }
      .isSealed)
  let note = try #require(try await store.note(id: id))
  #expect(note.isLocked)
  #expect(note.text == nil)
  #expect(note.isWaiting)
  #expect(note.updatedAt == 3)
  let blob = try #require(note.blob)
  #expect(
    try NotesCrypto.unlockLockedNote(blob, password: "lock password 12").text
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
  let (blob, noteKey) = try makeLockedNote("secret", password: "lock password 12")
  try await lockNote(store, locked, blob: blob, now: 2)
  // Uploaded first, so its delete leaves a tombstone.
  #expect(await sync.syncNow() == .idle)
  _ = try #require(try await deleteNote(store, deleted, now: 3))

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
  let (blob, _) = try makeLockedNote("secret", password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 2)
  _ = try #require(try await deleteNote(store, id, now: 3))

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
  let (blob, _) = try makeLockedNote("secret", password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 2)
  await fake.setLoseResponseAfterApply(true)
  #expect(await sync.syncNow() == .idle)
  await fake.setLoseResponseAfterApply(false)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(!note.isWaiting)
  #expect(note.blob == blob)
  #expect(try await fake.lock(id: id, key: key) == blob)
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
  let (blob, _) = try makeLockedNote("secret", password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 2)
  let deleted = try #require(try await deleteNote(store, id, now: 3))
  try await store.restore(deleted, timeZone: .gmt)

  let restored = try #require(try await store.note(id: id))
  #expect(restored.isLocked)
  #expect(restored.text == nil)
  #expect(restored.blob == blob)
  #expect(restored.isWaiting)

  #expect(await sync.syncNow() == .idle)
  #expect(try await fake.lock(id: id, key: key) == blob)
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
  let zebra = "ffffffff-0000-4000-8000-000000000000"
  let apple = "00000000-0000-4000-8000-000000000000"
  try await store.createNote(id: zebra, text: "zebra", now: 1)
  try await store.createNote(id: apple, text: "apple", now: 1)

  // Created zebra first, so an order by insertion would give it first in both.
  #expect(try await store.notes().map(\.id) == [apple, zebra])
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == [apple, zebra])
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

  let noKeyring = FakeNotesAPI()
  let freshStore = try await openStore(at: tempStoreURL("fresh-server"))
  let fresh = Sync(
    store: freshStore, api: noKeyring, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
    now: { testNow },
    masterKey: { key })
  #expect(await fresh.syncNow() == .serverWithoutTheNotes(.noKeyring))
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
  #expect(try await #require(try run.store.note(id: run.held)).isWaiting == false)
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
  #expect(try #require(try await store.note(id: tooLargeID)).isWaiting)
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
  #expect(try #require(try await store.note(id: badRequestID)).isWaiting)
  let largeRow = try #require(await fake.row(id: tooLargeID))
  #expect(
    try NotesCrypto.decryptNote(try #require(largeRow.blob), id: tooLargeID, key: key)
      == "too large")

  await fake.setPutError(id: badRequestID, error: nil)
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })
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
  #expect(try #require(try await store.note(id: badRequestID)).isWaiting)
  #expect(try #require(try await store.note(id: tooLargeID)).isWaiting)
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
      == .retrying("Notes couldn't sync. The server had a problem. Notes will try again."))
  #expect(try #require(try await store.note(id: id)).isWaiting)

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

  await fake.saveElsewhere(id: id, blob: nil)
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  #expect(await fake.putCalls() == [id])
}

/// The put that is refused leaves the note on its own version and the server's, and the sync ends there, before the note
/// goes up again.
@Test(.temporaryFolder) func anEditAfterAPushThatLeftTheNoteOnBothVersionsStillWaits() async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let device = try await Device(fake: fake, key: key)
  let id = try await device.write("first", at: 1)
  try await device.syncToIdle()
  let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
  await fake.saveElsewhere(id: id, blob: theirs)
  try await device.edit(id, to: "mine", at: 2)

  await fake.setPullsDown(true)
  _ = await device.sync.syncNow()
  await fake.setPullsDown(false)
  #expect(await fake.row(id: id)?.blob == theirs, "the note did not meet the server's text")
  #expect(try await device.texts() == ["copy: theirs", "mine"])

  try await device.edit(id, to: "mine, and on", at: 3)
  #expect(try #require(try await device.store.note(id: id)).isWaiting)
  let puts = await fake.putCalls().count
  try await device.syncToIdle()
  let putsOfIt = await fake.putCalls().dropFirst(puts).filter { $0 == id }.count
  #expect(putsOfIt == 1, "the edit went up on a base that the server refuses")
  let row = try #require(await fake.row(id: id))
  #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "mine, and on")
  #expect(try await device.texts() == ["copy: theirs", "mine, and on"])
}

@Test(.temporaryFolder) func lockedPushUploadsTheStoredBlobVerbatim() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  #expect(await sync.syncNow() == .idle)
  let (blob, _) = try makeLockedNote("secret", password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 2)

  #expect(await sync.syncNow() == .idle)
  #expect(try await fake.lock(id: id, key: key) == blob)
  #expect(
    try NotesCrypto.unlockLockedNote(
      try #require(try await fake.lock(id: id, key: key)), password: "lock password 12"
    )
    .text == "secret")
  let note = try #require(try await store.note(id: id))
  #expect(!note.isWaiting)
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
  #expect(!note.isWaiting)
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
      == .retrying("Notes couldn't sync. The server had a problem. Notes will try again."))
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
  #expect(await phoneSync.syncNow() == .idle)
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
    id: id, .plain("Ax"), typedOver: .text("A"), bringsBack: false, now: 4, timeZone: .gmt)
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
    #expect(try await store.notes().allSatisfy { !$0.isWaiting })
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
  let (blob, _) = try makeLockedNote("A, locked", password: "lock password 12")
  try await lockNote(phone.store, id, blob: blob, now: 2)
  #expect(await phone.sync.syncNow() == .idle)
  #expect(await mac.sync.syncNow() == .idle)
  let locked = try #require(try await mac.store.note(id: id))
  try #require(locked.isLocked, "the pull did not bring the lock")

  for (text, held) in [("Ax", "A"), ("Axy", "Ax")] {
    let answer = try await mac.store.writeEdit(
      id: id, .plain(text), typedOver: .text(held), bringsBack: true, now: 4, timeZone: .gmt)
    try #require(answer.copy != nil, "the edit typed into the locked note ended \(answer)")
  }
  #expect(try await mac.store.note(id: id) == locked, "the edit touched the locked row")
  #expect(await mac.sync.syncNow() == .idle)
  #expect(await phone.sync.syncNow() == .idle)

  for store in [mac.store, phone.store] {
    #expect(try await store.note(id: id)?.blob == blob)
    let others = try await store.notes().compactMap(\.text)
    #expect(others.count == 1, "one spell of typing made \(others)")
    #expect(others.first?.hasPrefix("Conflicted copy of “Ax”, ") == true)
    #expect(others.first?.hasSuffix("\n\nAxy") == true)
    #expect(try await store.notes().allSatisfy { !$0.isWaiting })
  }
}

@Test(.temporaryFolder)
func whatWasTypedIntoANoteAnotherDeviceDeletedBringsItBackOnEveryDevice() async throws {
  let id = testID()
  let (fake, mac, phone) = try await twoDevicesWithANote(id)
  _ = try #require(try await deleteNote(phone.store, id, now: 2))
  #expect(await phone.sync.syncNow() == .idle)
  #expect(await mac.sync.syncNow() == .idle)
  try #require(try await mac.store.note(id: id) == nil, "the pull did not bring the delete")
  try #require(await fake.row(id: id)?.isDeleted == true)

  #expect(
    try await mac.store.writeEdit(
      id: id, .plain("Ax"), typedOver: .text("A"), bringsBack: true,
      now: 4, timeZone: .gmt
    ).isBroughtBack)
  #expect(try await mac.store.note(id: id)?.isWaiting == true)
  #expect(await mac.sync.syncNow() == .idle)
  #expect(await phone.sync.syncNow() == .idle)
  for store in [mac.store, phone.store] {
    #expect(try await store.notes().map(\.text) == ["Ax"])
    #expect(try await store.notes().allSatisfy { !$0.isWaiting })
  }
}

@Test(.temporaryFolder) func anEditThatLeftNoTextBringsNoNoteBackAndMakesOrEmptiesNoCopy()
  async throws
{
  let store = try await openStore(at: tempStoreURL("emptied-note"))
  let (gone, locked) = (testID(), testID())
  func empty(_ id: String, typedOver held: String) async throws -> EditAnswer {
    try await store.writeEdit(
      id: id, .plain(""), typedOver: .text(held), bringsBack: true,
      now: 4, timeZone: .gmt)
  }
  #expect(try await empty(gone, typedOver: "A") == .notWritten(.gone))
  #expect(try await store.notes() == [])

  try await store.createNote(id: locked, text: "A", now: 1)
  let (blob, _) = try makeLockedNote("A", password: "lock password 12")
  try await lockNote(store, locked, blob: blob, now: 2)
  #expect(try await empty(locked, typedOver: "A") == .notWritten(.locked))
  #expect(try await store.notes().map(\.id) == [locked])
  let typed = try await store.writeEdit(
    id: locked, .plain("Ax"), typedOver: .text("A"), bringsBack: true,
    now: 3, timeZone: .gmt)
  let copy = try #require(typed.copy)
  #expect(try await empty(locked, typedOver: "Ax") == .notWritten(.locked))
  #expect(try await store.note(id: copy)?.text?.hasSuffix("\n\nAx") == true)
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
      id: id, .plain("typed"), typedOver: .text(""), bringsBack: true,
      now: 4, timeZone: .gmt)
    try #require(answer.isBroughtBack)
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
    #expect(try await store.notes().allSatisfy { !$0.isWaiting })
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
  try #require(
    try await deleteNote(store, gone, now: 2) != nil, "a delete gave back no note to restore")

  #expect(
    try await store.writeEdit(
      id: gone, .plain("typed"), typedOver: .text("temp"), bringsBack: false, now: 3, timeZone: .gmt
    )
      == .notWritten(.gone))
  #expect(try await deleteNote(store, gone, now: 4) == nil)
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
  try #require(try await deleteNote(store, id, now: 2) != nil)

  #expect(
    try await deleteNote(store, id, now: 3) == nil,
    "a delete waiting to upload was deleted again")
  #expect(
    try await store.writeEdit(
      id: id, .plain("typed"), typedOver: .text("uploaded"), bringsBack: false, now: 4,
      timeZone: .gmt)
      == .notWritten(.deleted))
  #expect(try await store.notes().isEmpty)
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.row(id: id)?.isDeleted == true, "the delete no longer waited")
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
      _ = try #require(try await deleteNote(store, deleted, now: 3))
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
  let (blob, _) = try makeLockedNote("secret", password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 2)
  await fake.setEditDuringPut { _ in
    do {
      _ = try #require(try await deleteNote(store, id, now: 3))
    } catch {
      Issue.record("the delete during the upload failed: \(error)")
    }
  }

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.notes().isEmpty)
  #expect(await fake.row(id: id)?.isDeleted == false)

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
      _ = try #require(try await deleteNote(store, id, now: 3))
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
      _ = try #require(try await deleteNote(store, id, now: 2))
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
  _ = try #require(try await deleteNote(store, id, now: 3))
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
      let deleted = try #require(try await deleteNote(store, id, now: 3))
      try await store.restore(deleted, timeZone: .gmt)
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
  #expect(note.isWaiting == false)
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
  let (blob, _) = try makeLockedNote("secret v2", password: "lock password 12")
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
  #expect(note.isWaiting)

  await fake.setEditDuringPut(nil)
  #expect(await sync.syncNow() == .idle)
  #expect(try await fake.lock(id: id, key: key) == blob)
  #expect(try #require(try await store.note(id: id)).isWaiting == false)
}

@Test(.temporaryFolder) func aBlobWriteOnATombstoneLandsNothing() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  #expect(await sync.syncNow() == .idle)
  _ = try #require(try await deleteNote(store, id, now: 2))
  let (blob, _) = try makeLockedNote("secret", password: "lock password 12")

  #expect(
    try await store.sealPlainNote(id: id, now: 3) { _ in blob } == .nothingToSeal(locked: nil))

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
  let deleted = try #require(try await deleteNote(store, id, now: 2))
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)

  try await store.restore(deleted, timeZone: .gmt)
  let restored = try #require(try await store.note(id: id))
  #expect(restored.text == "keep")
  #expect(restored.isWaiting)

  #expect(await sync.syncNow() == .idle)
  let row = try #require(await fake.row(id: id))
  #expect(!row.isDeleted)
  #expect(try #require(try await store.note(id: id)).isWaiting == false)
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
  _ = try #require(try await deleteNote(store, id, now: 2))

  #expect(
    try await store.writeEdit(
      id: id, .plain("typed over the delete"), typedOver: .text("going"), bringsBack: false, now: 3,
      timeZone: .gmt)
      == .notWritten(.deleted))
  #expect(try await store.notes().isEmpty)

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  let row = try #require(await fake.row(id: id))
  #expect(row.isDeleted)
  #expect(row.blob == nil)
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
      _ = try #require(try await deleteNote(store, deleted, now: 12))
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
  let (blob, _) = try makeLockedNote("secret plans", password: "pw")
  try await lockNote(store, id, blob: blob, now: FakeNotesAPI.clockStart)
  await fake.setPutError(id: id, error: refusal)

  #expect(await sync.syncNow() == .failed("A locked note last edited 2 days ago" + rest))
}

/// Its title would be that of a new note, and it has no text to shorten or to copy.
@Test(.temporaryFolder, arguments: [NotesAPIError.tooLarge, .badRequest])
func aRefusedDeleteIsSaidOfADeletedNote(refusal: NotesAPIError) async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)
  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)
  try #require(await sync.syncNow() == .idle)
  _ = try #require(try await deleteNote(store, id, now: 2))
  await fake.setPutError(id: id, error: refusal)

  #expect(await sync.syncNow() == .failed("A deleted note couldn't sync."))
}

/// What two notes were refused for in one sync, and which of them it sent first.
private let refusalsOfADeleteAndAText:
  [(ofTheDelete: NotesAPIError, ofTheText: NotesAPIError, deleteGoesFirst: Bool)] =
    [true, false].flatMap { goesFirst in
      [NotesAPIError.tooLarge, .badRequest].flatMap { ofTheDelete in
        [NotesAPIError.tooLarge, .badRequest].map { (ofTheDelete, $0, goesFirst) }
      }
    }

/// The sentence of a text tells the person a way out, and that of a delete none.
@Test(.temporaryFolder, arguments: refusalsOfADeleteAndAText)
func aRefusedTextIsSaidBeforeARefusedDelete(
  ofTheDelete: NotesAPIError, ofTheText: NotesAPIError, deleteGoesFirst: Bool
) async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)
  let (deleted, text) = (testID(), testID())
  try await store.createNote(id: deleted, text: "typed", now: 1)
  try await store.createNote(id: text, text: "Trip", now: 2)
  try #require(await sync.syncNow() == .idle)
  _ = try #require(try await deleteNote(store, deleted, now: 4))
  try await editNote(store, text, to: "Trip\nday one", now: deleteGoesFirst ? 5 : 3)
  await fake.setPutError(id: deleted, error: ofTheDelete)
  await fake.setPutError(id: text, error: ofTheText)

  #expect(
    await sync.syncNow()
      == .failed(
        ofTheText == .tooLarge
          ? "“Trip” is too large to sync. Shorten it or split it."
          : "“Trip” couldn't sync. Copy its text into a new note."))

  #expect(
    await Array(fake.putCalls().suffix(2))
      == (deleteGoesFirst ? [deleted, text] : [text, deleted]))
  await fake.setPutError(id: text, error: nil)
  #expect(await sync.syncNow() == .failed("A deleted note couldn't sync."))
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
  #expect(try #require(try await store.note(id: id)).isWaiting == false)
  #expect(await fake.changeCalls() == [0])
}

/// A server on which another device deletes the note before each of its first puts: each answer leaves the note waiting.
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

  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    let number = puts.withLock {
      $0 += 1
      return $0
    }
    if number <= conflicts {
      return .conflict(
        current: NoteRow(
          id: id, versions: try saved(["e9": number]), content: .deleted, updatedAt: number))
    }
    return try await inner.putNote(
      id: id, base: base, sameAsBase: sameAsBase, content: content, epoch: epoch)
  }

  func keyring() async throws -> KeyringRead {
    try await inner.keyring()
  }

  func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
    -> PutKeyringOutcome
  {
    try await inner.putKeyring(baseVersion: baseVersion, blob: blob, epoch: epoch)
  }
}

@Test(.temporaryFolder) func aNoteLeftWaitingAgainByTheOnceMoreRunWaitsForTheNextSync() async throws
{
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
  #expect(try #require(try await store.note(id: id)).isWaiting)
}

private struct LongLine: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let line: String
  let name: String

  init(_ testDescription: String, _ line: String, namedAs name: String) {
    (self.testDescription, self.line, self.name) = (testDescription, line, name)
  }

  static let all = [
    LongLine("of 3 MB", x(3_000_000), namedAs: x(60) + "…"),
    LongLine("one character past the name", x(61), namedAs: x(60) + "…"),
    LongLine("as long as the name", x(60), namedAs: x(60)),
    LongLine(
      "of characters written as two", many("e\u{301}", 61), namedAs: many("e\u{301}", 60) + "…"),
    LongLine(
      "of one character without end", "e" + many("\u{301}", 1_500_000),
      namedAs: "e" + many("\u{301}", 599) + "…"),
    LongLine(
      "that goes on where its reading ends", "[plan](\(x(9_980))) of a long trip",
      namedAs: "plan of a long t…"),
    LongLine(
      "that goes on behind spaces", "plan" + many(" ", 10_000) + "of a trip", namedAs: "plan…"),
    LongLine(
      "of an image whose address goes on past its reading", "![photo](data:\(x(3_000_000)))",
      namedAs: "![photo](data:\(x(46))…"),
    LongLine("that ends where its reading ends", "**\(x(5))**\(many(" ", 9_991))", namedAs: x(5)),
  ]

  private static func many(_ text: String, _ count: Int) -> String {
    String(repeating: text, count: count)
  }

  private static func x(_ count: Int) -> String { many("x", count) }
}

/// What the person is to do stands after the name, and would be out of sight behind a whole line of such a note.
@Test(.temporaryFolder, arguments: LongLine.all)
private func aRefusedNoteWithALongFirstLineIsNamedByItsBeginning(_ long: LongLine) async throws {
  let (text, name) = (long.line + "\nbody", long.name)
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)
  let id = testID()
  try await store.createNote(id: id, text: text, now: 1)

  await fake.setPutError(id: id, error: .tooLarge)
  let tooLarge = await sync.syncNow()
  #expect(
    tooLarge == .failed("“\(name)” is too large to sync. Shorten it or split it."))
  await fake.setPutError(id: id, error: .badRequest)
  let rejected = await sync.syncNow()
  #expect(rejected == .failed("“\(name)” couldn't sync. Copy its text into a new note."))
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
  let (blob, _) = try makeLockedNote("older", password: "old password 12")
  try await lockNote(store, older, blob: blob, now: 2)
  let newer = testID()
  try await store.createNote(id: newer, text: "newer", now: 3)
  let (rewrapped, _) = try makeLockedNote("older", password: "new password 12")

  #expect(
    try await store.rewrapLockedBlobs([BlobChange(id: older, expected: blob, blob: rewrapped)]).map(
      \.id) == [
        older
      ])

  let note = try #require(try await store.note(id: older))
  #expect(note.blob == rewrapped)
  #expect(note.updatedAt == 2)
  #expect(note.isWaiting)
  #expect(try await store.notes().map(\.id) == [newer, older])
}

@Test(.temporaryFolder) func aLockedBlobReplacedDuringItsOwnUploadStillWaitsAndGoesUpNext()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let first = try makeLockedNote("secret", password: "lock password 12")
  try await lockNote(store, id, blob: first.blob, now: 2)
  #expect(await sync.syncNow() == .idle)
  let second = try await editLockedNote(
    store, id, to: "secret v2", openedAs: OpenLock(blob: first.blob, key: first.key), now: 3)
  let third = Mutex<LockedNote?>(nil)
  await fake.setEditDuringPut { _ in
    do {
      let edited = try await editLockedNote(
        store, id, to: "secret v3", openedAs: second, now: 4)
      third.withLock { $0 = edited.blob }
    } catch {
      Issue.record("the blob write during the upload failed: \(error)")
    }
  }

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  let typedDuringTheUpload = try #require(third.withLock { $0 })
  #expect(note.blob == typedDuringTheUpload)
  #expect(note.isWaiting)
  #expect(try await fake.lock(id: id, key: key) == second.blob)

  await fake.setEditDuringPut(nil)
  #expect(await sync.syncNow() == .idle)
  #expect(try await fake.lock(id: id, key: key) == typedDuringTheUpload)
  #expect(try #require(try await store.note(id: id)).isWaiting == false)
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
  await fake.saveElsewhere(id: id, blob: theirs)
  _ = try #require(try await deleteNote(store, id, now: 2))

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id)?.text == "theirs")
  #expect(try #require(try await store.note(id: id)).isWaiting == false)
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
  let (theirs, _) = try makeLockedNote("sealed elsewhere", password: "lock password 12")
  try await fake.saveElsewhere(id: id, lock: theirs, key: key)
  _ = try #require(try await deleteNote(store, id, now: 2))

  #expect(await sync.syncNow() == .idle)
  #expect(
    await fake.row(id: id)?.isDeleted == false,
    "the delete went up over the other device's locked note")
  #expect(try await fake.lock(id: id, key: key) == theirs)
  let note = try #require(
    try await store.note(id: id), "the note the other device locked left this device")
  #expect(note.blob == theirs)
  #expect(note.isWaiting == false)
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
  await fake.placeRow(
    id: id, versions: try saved(["e1": 1]), saveNumber: 1,
    blob: try NotesCrypto.encryptNote("x", id: id, key: key))

  _ = await sync.syncNow()
  #expect(try await store.notes().isEmpty, "a row under \(id) was stored")
}
