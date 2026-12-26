import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Synchronization
import Testing

@Test(.temporaryFolder) func anEditConflictKeepsBothTextsAndDoesNotLoop() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  #expect(await sync.syncNow() == .idle)
  let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
  await fake.saveElsewhere(id: id, blob: theirs)
  try await editNote(store, id, to: "mine v2", now: 2)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "mine v2")
  let copies = try await store.notes().filter { $0.id != id }
  #expect(copies.count == 1)
  let copy = try #require(copies.first)
  let copyText = try #require(copy.text)
  #expect(copyText.hasPrefix("Conflicted copy of “mine v2”"))
  #expect(copyText.contains("theirs"))
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })
  let row = await fake.row(id: copy.id)
  let uploaded = try #require(row?.blob)
  #expect(try NotesCrypto.decryptNote(uploaded, id: copy.id, key: key) == copy.text)

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.notes().count == 2)
}

@Test(.temporaryFolder) func aLostResponseAfterTheServerAppliedAcceptsTheSameText() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "sent", now: 1)
  await fake.setLoseResponseAfterApply(true)
  #expect(await sync.syncNow() == .idle)
  await fake.setLoseResponseAfterApply(false)
  #expect(await fake.row(id: id)?.saveNumber == 1)
  #expect(try #require(try await store.note(id: id)).isWaiting)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "sent")
  #expect(!note.isWaiting)
  #expect(try await store.notes().count == 1)
  // The refusal says whose save the row holds, and there is nothing else to send
  #expect(await fake.putCalls() == [id, id])
}

@Test(.temporaryFolder) func aWaitingNoteSurvivesThePullWhileItsPushIsRejected() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  #expect(await sync.syncNow() == .idle)
  let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
  await fake.saveElsewhere(id: id, blob: theirs)
  try await editNote(store, id, to: "mine v2", now: 2)
  await fake.setPutError(id: id, error: .badRequest)

  #expect(
    await sync.syncNow() == .failed("“mine v2” couldn't sync. Copy its text into a new note."))
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "mine v2")
  #expect(note.isWaiting)

  await fake.setPutError(id: id, error: nil)
  #expect(await sync.syncNow() == .idle)
  let row = try #require(await fake.row(id: id))
  let blob = try #require(row.blob)
  #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "mine v2")
}

@Test(.temporaryFolder) func aLocallyNewerNoteWinsOverAnOlderRestoredServerRowInTheSameSync()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  #expect(await sync.syncNow() == .idle)
  let old = await fake.copy()
  await fake.setLoseResponseAfterApply(true)
  try await editNote(store, id, to: "v2", now: 2)
  #expect(await sync.syncNow() == .idle)
  await fake.setLoseResponseAfterApply(false)
  #expect(await sync.syncNow() == .idle)

  await fake.restore(old)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "v2")
  #expect(!note.isWaiting)
  #expect(try await store.notes().map(\.id) == [id])
  let row = try #require(await fake.row(id: id))
  let blob = try #require(row.blob)
  #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "v2")
}

@Test(.temporaryFolder) func aServerRestoreRecreatesTheNotesItLostInTheSameSync() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "precious", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.restore(await fake.copy(without: id))

  #expect(await sync.syncNow() == .idle)
  let row = try #require(
    await fake.row(id: id), "the sync that found the restore did not send the lost note back")
  #expect(row.saveNumber == 1)
  let blob = try #require(row.blob)
  #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "precious")
  #expect(try #require(try await store.note(id: id)).isWaiting == false)
}

@Test(.temporaryFolder) func anUndecryptableNoteFailsTheSyncAndHoldsTheResumePoint() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  await fake.saveElsewhere(id: id, blob: Data([0x07, 0x01, 0x02, 0x03]))

  let first = await sync.syncNow()
  guard case .failed(let firstMessage) = first else {
    Issue.record("the sync did not fail on the undecryptable row: \(first)")
    return
  }
  #expect(
    firstMessage
      == "A note last edited 2 days ago couldn't be decrypted. Notes can't sync until it is repaired. What you write stays on this device."
  )
  #expect(try await store.notes().isEmpty)
  #expect(await fake.changeCalls() == [0])

  let retried = await sync.syncNow()
  guard case .failed(let retriedMessage) = retried else {
    Issue.record("the retried sync did not fail on the undecryptable row: \(retried)")
    return
  }
  #expect(retriedMessage.hasPrefix("A note last edited "))
  #expect(
    retriedMessage.hasSuffix(
      "Notes can't sync until it is repaired. What you write stays on this device."))
  #expect(await fake.changeCalls() == [0, 0])
}

@Test(.temporaryFolder) func aBlobMovedBetweenNotesStopsTheSyncAndHoldsTheResumePoint() async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let sealedFor = testID()
  let arrivesAs = testID()
  let blob = try NotesCrypto.encryptNote("another note's text", id: sealedFor, key: key)
  await fake.saveElsewhere(id: arrivesAs, blob: blob)

  let status = await sync.syncNow()
  guard case .failed(let message) = status else {
    Issue.record(
      "the sync did not fail on the blob moved between notes: \(String(describingForTest: status))")
    return
  }
  #expect(message.hasPrefix("A note last edited "))
  #expect(
    message.hasSuffix(
      "Notes can't sync until it is repaired. What you write stays on this device."))
  #expect(try await store.notes().isEmpty)
  #expect(await fake.putCalls().isEmpty)
  #expect(await fake.changeCalls() == [0])
}

@Test(.temporaryFolder) func aPulledLockedNoteStoresTheServersBlobVerbatim() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  let (blob, _) = try makeLockedNote("secret", password: "lock password 12")
  try await fake.saveElsewhere(id: id, lock: blob, key: key)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.isLocked)
  #expect(note.text == nil)
  #expect(note.blob == blob)
  #expect(!note.isWaiting)

  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls().isEmpty)
  let row = try #require(await fake.row(id: id))
  #expect(try await fake.lock(id: id, key: key) == blob)
  #expect(row.saveNumber == 1)
}

@Test(.temporaryFolder) func aMovedRowTakesNoLockedBlobAndTwoWritesLandTogether() async throws {
  let store = try await openStore(at: tempStoreURL("lock-guards"))
  let id = testID()
  let other = testID()
  let third = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  try await store.createNote(id: other, text: "plain", now: 2)
  try await store.createNote(id: third, text: "third", now: 2)
  let (blob, _) = try makeLockedNote("secret", password: "lock password 12")
  try await lockNote(store, id, blob: blob, now: 3)

  let (relock, _) = try makeLockedNote("secret", password: "lock password 12")
  #expect(try await !store.sealPlainNote(id: id, now: 4) { _ in relock }.isSealed)
  #expect(
    try await store.rewrapLockedBlobs([BlobChange(id: other, expected: blob, blob: relock)]).isEmpty
  )
  #expect(try await store.note(id: other)?.text == "plain")

  let (thirdBlob, _) = try makeLockedNote("third", password: "lock password 12")
  try await lockNote(store, third, blob: thirdBlob, now: 3)
  let (rewrapped, _) = try makeLockedNote("rewrapped", password: "lock password 12")
  let (seal, _) = try makeLockedNote("third", password: "lock password 12")
  #expect(
    try await store.rewrapLockedBlobs(
      [
        BlobChange(id: id, expected: blob, blob: rewrapped),
        BlobChange(id: third, expected: thirdBlob, blob: seal),
      ]
    ).map(\.id) == [id, third])
  let note = try #require(try await store.note(id: id))
  #expect(note.blob == rewrapped)
  #expect(note.isWaiting)
  #expect(note.updatedAt == 3)
  let sealed = try #require(try await store.note(id: third))
  #expect(sealed.isLocked)
  #expect(sealed.text == nil)
  #expect(sealed.blob == seal)
}

@Test(.temporaryFolder) func aRestoreDuringAnInFlightDeleteSurvivesTheAcceptedPush() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "keep", now: 1)
  #expect(await sync.syncNow() == .idle)
  let deleted = try #require(try await deleteNote(store, id, now: 2))

  await fake.setEditDuringPut { _ in
    do {
      try await store.restore(deleted, timeZone: .gmt)
    } catch {
      Issue.record("the in-flight restore failed: \(error)")
    }
  }
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id)?.text == "keep")

  await fake.setEditDuringPut(nil)
  #expect(await sync.syncNow() == .idle)
  let row = try #require(await fake.row(id: id))
  #expect(!row.isDeleted)
  let blob = try #require(row.blob)
  #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "keep")
}

private final class ChangesDrop: NotesAPI {
  private let inner: FakeNotesAPI
  private let drop: Int
  private let failure: NotesAPIError
  private let calls = Mutex(0)

  init(_ inner: FakeNotesAPI, drop: Int, failure: NotesAPIError = .network) {
    self.inner = inner
    self.drop = drop
    self.failure = failure
  }

  func changes(since: Int) async throws -> ChangesResponse {
    let callNumber = calls.withLock {
      $0 += 1
      return $0
    }
    if callNumber == drop { throw failure }
    return try await inner.changes(since: since)
  }

  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    try await inner.putNote(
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

@Test(.temporaryFolder)
func aPlainEditMeetingAnotherDevicesLockKeepsTheLockAndUploadsTheEditAsACopyInOneSync()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  #expect(await sync.syncNow() == .idle)
  let (lock, _) = try makeLockedNote("locked elsewhere", password: "lock password 12")
  try await fake.saveElsewhere(id: id, lock: lock, key: key)
  let lockedAt = try #require(await fake.row(id: id)).updatedAt
  try await editNote(store, id, to: "mine v2", now: 2)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.blob == lock, "the plain edit replaced the other device's lock here")
  #expect(!note.isWaiting)
  #expect(note.updatedAt == lockedAt)
  let row = try #require(await fake.row(id: id))
  #expect(
    try await fake.lock(id: id, key: key) == lock,
    "the plain edit replaced the other device's lock on the server")
  #expect(row.saveNumber == 2)

  let copy = try #require(try await store.notes().first { $0.id != id })
  let formatter = DateFormatter()
  formatter.locale = Locale(identifier: "en_US_POSIX")
  formatter.timeZone = .gmt
  formatter.dateFormat = "yyyy-MM-dd HH:mm"
  let date = formatter.string(from: Date(timeIntervalSince1970: Double(lockedAt) / 1000))
  #expect(copy.text == "Conflicted copy of “mine v2”, \(date)\n\nmine v2")
  #expect(copy.updatedAt == lockedAt)
  #expect(!copy.isWaiting, "the copy did not go up in the same sync")
  let uploaded = try #require(await fake.row(id: copy.id)?.blob)
  #expect(try NotesCrypto.decryptNote(uploaded, id: copy.id, key: key) == copy.text)
  #expect(try await store.notes().count == 2)
}

@Test(.temporaryFolder) func aTombstoneLosingToAServerEditKeepsTheServerText() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  #expect(await sync.syncNow() == .idle)

  let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
  await fake.saveElsewhere(id: id, blob: theirs)
  _ = try #require(try await deleteNote(store, id, now: 2))

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "theirs")
  #expect(!note.isWaiting)
  #expect(try await store.notes().map(\.id) == [id])

  #expect(await sync.syncNow() == .idle)
  let pushes = await fake.putCalls()
  #expect(pushes == [id, id])
  #expect(await fake.row(id: id)?.saveNumber == 2)
}

@Test(.temporaryFolder) func anEditOfANoteTheServerLostGoesUpAtTheFirstPut() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  await fake.setMaxPageSize(1)
  let (store, _) = try await makeClient(fake: fake, key: key)
  let sync = Sync(
    store: store, api: ChangesDrop(fake, drop: 5), locale: .autoupdatingCurrent,
    calendar: .autoupdatingCurrent,
    now: { testNow },
    masterKey: { key })

  let keptID = testID()
  let lostID = testID()
  try await store.createNote(id: keptID, text: "kept", now: 1)
  try await store.createNote(id: lostID, text: "precious", now: 2)
  #expect(await sync.syncNow() == .idle)

  await fake.restore(await fake.copy(without: lostID))
  #expect(await sync.syncNow() == .idle)
  #expect(try #require(try await store.note(id: lostID)).isWaiting == false)

  try await editNote(store, lostID, to: "edited offline", now: 3)
  #expect(await sync.syncNow() == .idle)
  #expect(try #require(try await store.note(id: lostID)).text == "edited offline")

  let row = try #require(await fake.row(id: lostID))
  #expect(row.saveNumber == 1)
  let blob = try #require(row.blob)
  #expect(try NotesCrypto.decryptNote(blob, id: lostID, key: key) == "edited offline")
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })
  let calls = await fake.changeCalls()
  #expect(calls == [0, 1, 2, 0, 1, 2], "a put of a note with no row was answered with a pull")
}

@Test(.temporaryFolder) func aFullResyncInterruptedMidWalkStillSweepsWhenItResumes() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  await fake.setMaxPageSize(1)
  let (store, _) = try await makeClient(fake: fake, key: key)
  let sync = Sync(
    store: store, api: ChangesDrop(fake, drop: 6), locale: .autoupdatingCurrent,
    calendar: .autoupdatingCurrent,
    now: { testNow },
    masterKey: { key })

  let keptID = testID()
  let otherID = testID()
  let lostID = testID()
  try await store.createNote(id: keptID, text: "kept", now: 1)
  try await store.createNote(id: otherID, text: "other", now: 2)
  try await store.createNote(id: lostID, text: "lost", now: 3)
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })

  await fake.restore(await fake.copy(without: lostID))

  #expect(await sync.syncNow() == .idle)
  #expect(try #require(try await store.note(id: lostID)).isWaiting == false)
  #expect(try #require(try await store.note(id: keptID)).isWaiting == false)

  #expect(await sync.syncNow() == .idle)
  let calls = await fake.changeCalls()
  #expect(
    Array(calls.prefix(7)) == [0, 1, 2, 3, 0, 1, 2],
    "the interrupted walk did not resume where it stopped")
  let row = try #require(
    await fake.row(id: lostID), "the sweep's note did not go up in the sync that swept it")
  #expect(row.saveNumber == 1)
  let blob = try #require(row.blob)
  #expect(try NotesCrypto.decryptNote(blob, id: lostID, key: key) == "lost")
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })
}

@Test(.temporaryFolder) func aTooLargeNoteIsStillNamedWhenThePullGoesOffline() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, _) = try await makeClient(fake: fake, key: key)
  let sync = Sync(
    store: store, api: ChangesDrop(fake, drop: 1), locale: .autoupdatingCurrent,
    calendar: .autoupdatingCurrent,
    now: { testNow },
    masterKey: { key })

  let id = testID()
  try await store.createNote(id: id, text: "too large", now: 1)
  await fake.setPutError(id: id, error: .tooLarge)

  #expect(
    await sync.syncNow() == .failed("“too large” is too large to sync. Shorten it or split it."))
  #expect(try #require(try await store.note(id: id)).isWaiting)
}

@Test(.temporaryFolder) func aTombstoneSurvivesAnOlderRestoredServerRow() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  #expect(await sync.syncNow() == .idle)
  let old = await fake.copy()
  try await editNote(store, id, to: "v2", now: 2)
  #expect(await sync.syncNow() == .idle)
  _ = try #require(try await deleteNote(store, id, now: 3))

  await fake.restore(old)

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: id) == nil)
  #expect(await fake.row(id: id)?.isDeleted == true)
}

@Test(.temporaryFolder) func anEditTypedDuringItsOwnUploadLeavesOneNoteAndNoConflictCopy()
  async throws
{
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
      try await editNote(store, id, to: "v3", now: 3)
    } catch {
      Issue.record("the in-flight edit failed: \(error)")
    }
  }
  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "v3")
  #expect(note.isWaiting)
  let uploaded = try #require(await fake.row(id: id))
  #expect(try NotesCrypto.decryptNote(try #require(uploaded.blob), id: id, key: key) == "v2")

  await fake.setEditDuringPut(nil)
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.notes().map(\.text) == ["v3"])
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })
  let row = try #require(await fake.row(id: id))
  #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "v3")
}

@Test(.temporaryFolder) func anEditDuringThePullKeepsTheTypedText() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  #expect(await sync.syncNow() == .idle)
  let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
  await fake.saveElsewhere(id: id, blob: theirs)

  await fake.setChangesWait {
    do {
      try await editNote(store, id, to: "mine", now: 2)
    } catch {
      Issue.record("the in-flight edit failed: \(error)")
    }
  }
  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "mine")
  #expect(note.isWaiting)

  await fake.setChangesWait(nil)
  #expect(await sync.syncNow() == .idle)
  #expect(try #require(try await store.note(id: id)).text == "mine")
  #expect(try await store.notes().filter { $0.text?.contains("theirs") == true }.count == 1)
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })
  let row = try #require(await fake.row(id: id))
  #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "mine")
}

@Test(.temporaryFolder) func aPulledNoteCarriesTheServersEditTime() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  await fake.saveElsewhere(
    id: id, blob: try NotesCrypto.encryptNote("from elsewhere", id: id, key: key))
  #expect(await sync.syncNow() == .idle)
  let serverRow = try #require(await fake.row(id: id))
  #expect(try await store.note(id: id)?.updatedAt == serverRow.updatedAt)

  await fake.saveElsewhere(
    id: id, blob: try NotesCrypto.encryptNote("edited elsewhere", id: id, key: key))
  #expect(await sync.syncNow() == .idle)
  let editedRow = try #require(await fake.row(id: id))
  #expect(try await store.note(id: id)?.updatedAt == editedRow.updatedAt)
}

@Test(.temporaryFolder) func anEditToALaterNoteDuringAnEarlierUploadGoesUpWithItsLatestText()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let first = testID()
  let later = testID()
  try await store.createNote(id: first, text: "first", now: 1)
  try await store.createNote(id: later, text: "v1", now: 2)
  await fake.setEditDuringPut { id in
    guard id == first else { return }
    do {
      try await editNote(store, later, to: "v2 typed during the upload", now: 3)
    } catch {
      Issue.record("the edit during the earlier upload failed: \(error)")
    }
  }

  #expect(await sync.syncNow() == .idle)
  let row = try #require(await fake.row(id: later))
  let uploaded = try #require(row.blob)
  #expect(
    try NotesCrypto.decryptNote(uploaded, id: later, key: key) == "v2 typed during the upload")
  let note = try #require(try await store.note(id: later))
  #expect(note.text == "v2 typed during the upload")
  #expect(!note.isWaiting)
  #expect(try await store.notes().map(\.id).sorted() == [first, later].sorted())
}

@Test(.temporaryFolder) func aConflictCopysLineDatesTheServersEditToTheMinute() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  // A zone no device is likely in: dated in the device's instead, the line would differ on any machine.
  let zone = try #require(TimeZone(identifier: "Pacific/Kiritimati"))
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = zone
  let store = try await openStore(at: tempStoreURL("conflict-copy-line"))
  let sync = Sync(
    store: store, api: fake, locale: .autoupdatingCurrent, calendar: calendar, now: { testNow },
    masterKey: { key })

  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  #expect(await sync.syncNow() == .idle)
  let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
  await fake.saveElsewhere(id: id, blob: theirs)
  try await editNote(store, id, to: "mine v2", now: 2)
  #expect(await sync.syncNow() == .idle)

  let formatter = DateFormatter()
  formatter.locale = Locale(identifier: "en_US_POSIX")
  formatter.timeZone = zone
  formatter.dateFormat = "yyyy-MM-dd HH:mm"
  let serverEditedAt = try #require(await fake.row(id: id)).updatedAt
  let date = formatter.string(from: Date(timeIntervalSince1970: Double(serverEditedAt) / 1000))
  let copy = try #require(try await store.notes().first { $0.id != id })
  #expect(copy.text == "Conflicted copy of “mine v2”, \(date)\n\ntheirs")
}

@Test(.temporaryFolder) func aConflictCopysLineQuotesTheTitleAsTheListShowsIt() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.saveElsewhere(
    id: id, blob: try NotesCrypto.encryptNote("theirs", id: id, key: key))
  try await editNote(store, id, to: "## Trip **plan** with [maps](https://example.com)", now: 2)
  #expect(await sync.syncNow() == .idle)

  let copy = try #require(try await store.notes().first { $0.id != id })
  #expect(try #require(copy.text).hasPrefix("Conflicted copy of “Trip plan with maps”, "))
}

@Test(.temporaryFolder) func aConflictCopyTookTheServersEditTime() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  #expect(await sync.syncNow() == .idle)
  let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
  await fake.saveElsewhere(id: id, blob: theirs)
  let serverEditedAt = try #require(await fake.row(id: id)).updatedAt
  try await editNote(store, id, to: "mine v2", now: 5_000)
  #expect(await sync.syncNow() == .idle)

  let copy = try #require(try await store.notes().first { $0.id != id })
  #expect(copy.updatedAt == serverEditedAt)
}

@Test(.temporaryFolder) func aNoteBackFromALostDeleteCarriesTheServersEditTime() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  #expect(await sync.syncNow() == .idle)
  let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
  await fake.saveElsewhere(id: id, blob: theirs)
  _ = try #require(try await deleteNote(store, id, now: 2))

  #expect(await sync.syncNow() == .idle)
  #expect(
    try await store.note(id: id)?.updatedAt == (try #require(await fake.row(id: id))).updatedAt)
}

@Test(.temporaryFolder) func anOlderRestoredServerDeleteDoesNotRemoveANewerLocalNote() async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)

  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.saveElsewhere(id: id, blob: nil)
  let deleted = await fake.copy()
  let theirs = try NotesCrypto.encryptNote("v2 from elsewhere", id: id, key: key)
  await fake.saveElsewhere(id: id, blob: theirs)
  #expect(await sync.syncNow() == .idle)

  await fake.restore(deleted)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "v2 from elsewhere")
  #expect(!note.isWaiting, "the kept note did not go up in the sync that found the restore")
  let row = try #require(await fake.row(id: id))
  #expect(!row.isDeleted)
  let blob = try #require(row.blob)
  #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "v2 from elsewhere")
}

@Test(.temporaryFolder) func aResyncKeepsTheNoteArrivingOnItsLastPage() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  await fake.setMaxPageSize(2)
  let (store, sync) = try await makeClient(fake: fake, key: key)

  var ids: [String] = []
  for index in 0..<3 {
    let id = testID()
    ids.append(id)
    try await store.createNote(id: id, text: "note \(index)", now: index + 1)
  }
  #expect(await sync.syncNow() == .idle)
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })

  await fake.restore(await fake.copy())

  #expect(await sync.syncNow() == .idle)
  let calls = await fake.changeCalls()
  #expect(calls == [0, 2, 0, 2])
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })
}

@Test(.temporaryFolder) func aSecondRestoreDuringAnInterruptedResyncSweepsWhatTheFirstWalkSaw()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  await fake.setMaxPageSize(1)
  let (store, _) = try await makeClient(fake: fake, key: key)
  let sync = Sync(
    store: store, api: ChangesDrop(fake, drop: 5), locale: .autoupdatingCurrent,
    calendar: .autoupdatingCurrent,
    now: { testNow },
    masterKey: { key })

  let keptID = testID()
  let lostID = testID()
  try await store.createNote(id: keptID, text: "kept", now: 1)
  try await store.createNote(id: lostID, text: "precious", now: 2)
  #expect(await sync.syncNow() == .idle)

  let withoutKept = await fake.copy(without: keptID)
  await fake.restore(await fake.copy(without: lostID))
  #expect(await sync.syncNow() == .idle)

  await fake.restore(withoutKept)

  #expect(await sync.syncNow() == .idle)
  let row = try #require(
    await fake.row(id: keptID), "the swept note did not go up in the sync that swept it")
  #expect(row.saveNumber == 1)
  let blob = try #require(row.blob)
  #expect(try NotesCrypto.decryptNote(blob, id: keptID, key: key) == "kept")
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })
}

@Test(.temporaryFolder) func aChangesPageTheServerRefusesEndsTheSyncAsOneThatRetries() async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, _) = try await makeClient(fake: fake, key: key)
  let sync = Sync(
    store: store, api: ChangesDrop(fake, drop: 1, failure: .badRequest),
    locale: .autoupdatingCurrent,
    calendar: .autoupdatingCurrent, now: { testNow }, masterKey: { key })

  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)

  #expect(await sync.syncNow() == .retrying("Notes couldn't sync. Notes will try again."))
  #expect(try #require(try await store.note(id: id)).isWaiting == false)
}

@Test(.temporaryFolder) func aLockedBlobWriteAgainstABlobTheRowNoLongerHoldsLandsNothing()
  async throws
{
  let store = try await openStore(at: tempStoreURL("lock-stale-blob"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let (held, _) = try makeLockedNote("secret", password: "lock password 12")
  try await lockNote(store, id, blob: held, now: 2)
  let (stale, _) = try makeLockedNote("an older seal", password: "lock password 12")
  let (relocked, _) = try makeLockedNote("relocked", password: "lock password 12")

  #expect(
    try await store.rewrapLockedBlobs([BlobChange(id: id, expected: stale, blob: relocked)]).isEmpty
  )
  let note = try #require(try await store.note(id: id))
  #expect(note.blob == held)
  #expect(note.updatedAt == 2)
}

@Test(.temporaryFolder) func aOnePageResyncSweepsWhatAnInterruptedWalkHadSeen() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  await fake.setMaxPageSize(1)
  let (store, _) = try await makeClient(fake: fake, key: key)
  let sync = Sync(
    store: store, api: ChangesDrop(fake, drop: 5), locale: .autoupdatingCurrent,
    calendar: .autoupdatingCurrent,
    now: { testNow },
    masterKey: { key })

  let keptID = testID()
  let lostID = testID()
  try await store.createNote(id: keptID, text: "kept", now: 1)
  try await store.createNote(id: lostID, text: "precious", now: 2)
  #expect(await sync.syncNow() == .idle)
  #expect(await fake.changeCalls() == [0, 1, 2])

  let withoutKept = await fake.copy(without: keptID)
  await fake.restore(await fake.copy(without: lostID))
  #expect(await sync.syncNow() == .idle)

  // One page this time, so the sweep that ends it finds the id list the interrupted walk left.
  await fake.setMaxPageSize(2)
  await fake.restore(withoutKept)

  #expect(await sync.syncNow() == .idle)
  let row = try #require(
    await fake.row(id: keptID), "the swept note did not go up in the sync that swept it")
  #expect(row.saveNumber == 1)
  #expect(try await store.notes().allSatisfy { !$0.isWaiting })
}

@Test(.temporaryFolder) func aNoteLeftOnBothVersionsByARunThatWentOfflineWaitsForTheNextSync()
  async throws
{
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let store = try await openStore(at: tempStoreURL("offline-on-both"))
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = .gmt
  let sync = Sync(
    store: store, api: ChangesDrop(fake, drop: 2), locale: Locale(identifier: "en_US"),
    calendar: calendar, now: { testNow },
    masterKey: { key })

  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.saveElsewhere(id: id, blob: nil)
  try await editNote(store, id, to: "mine v2", now: 2)

  #expect(await sync.syncNow() == .idle)
  #expect(try #require(try await store.note(id: id)).isWaiting)
  #expect(await fake.row(id: id)?.isDeleted == true)

  #expect(await sync.syncNow() == .idle)
  #expect(try #require(try await store.note(id: id)).isWaiting == false)
  let row = try #require(await fake.row(id: id))
  #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "mine v2")
}

@Test(.temporaryFolder) func aCancelledChangesRequestEndsTheSyncAsOneThatRetries() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let store = try await openStore(at: tempStoreURL("cancelled-changes"))
  let sync = Sync(
    store: store, api: ChangesDrop(fake, drop: 1, failure: .cancelled),
    locale: Locale(identifier: "en_US"),
    calendar: .current, now: { testNow }, masterKey: { key })

  #expect(await sync.syncNow() == .retrying("Notes couldn't sync. Notes will try again."))
}

/// A page ends at a number of bytes too, so one far shorter than the most rows has others behind it, and the last page
/// after one that ended at a bound may be empty. A walk from 0 ends with that one, and only then is a note that no page
/// had known for lost.
@Test(
  .temporaryFolder,
  arguments: [(rows: 500, bytes: 1, pages: 3), (rows: 3, bytes: 1 << 20, pages: 2), (1, 1, 4)])
func aWalkOverPagesThatEndEarlyAndAnEmptyLastOneTakesEveryNoteAndPutsTheLostOneBack(
  rows: Int, bytes: Int, pages: Int
) async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let phone = try await Device(fake: fake, key: key)
  let mac = try await Device(fake: fake, key: key)
  for text in ["first", "second", "third"] { _ = try await phone.write(text, at: 1) }
  try await phone.syncToIdle()
  let copy = await fake.copy()
  let lost = try await mac.write("lost", at: 2)
  try await mac.syncToIdle()
  await fake.restore(copy)
  await fake.setMaxPageSize(rows)
  await fake.setMaxPageBytes(bytes)

  let asked = await fake.changeCalls().count
  let fresh = try await Device(fake: fake, key: key)
  try await fresh.syncToIdle()
  #expect(await fake.changeCalls().count - asked == pages)
  #expect(try await fresh.texts() == ["first", "second", "third"])

  let putBefore = await fake.putCalls().count
  try await mac.syncToIdle()
  #expect(try await mac.texts() == ["first", "lost", "second", "third"])
  #expect(
    await fake.putCalls().dropFirst(putBefore) == [lost],
    "a note of a later page was taken for lost, or the lost one was not put back")
  try await fresh.syncToIdle()
  #expect(try await fresh.texts() == ["first", "lost", "second", "third"])
}

/// A note that another device deleted is typed into as the pull runs, and is there again on no version; the page brings the
/// row of the same note, brought back elsewhere. Deleted here before it went up, it would leave nothing to push that meets
/// the row, and no later page names it.
@Test(.temporaryFolder) func aRowThatAPageBringsToANoteOnNoVersionIsNotPassedOver() async throws {
  let key = NotesCrypto.makeMasterKey()
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let phone = try await Device(fake: fake, key: key)
  let mac = try await Device(fake: fake, key: key)
  let id = try await phone.write("theirs", at: 1)
  for device in [phone, mac] { try await device.syncToIdle() }
  let deleted = try await mac.delete(id, at: 2)
  for device in [mac, phone] { try await device.syncToIdle() }
  #expect(try await phone.texts() == [])
  try await mac.undo(deleted)
  try await mac.syncToIdle()

  let answer = Mutex<EditAnswer?>(nil)
  await fake.setChangesWait { [fake] in
    await fake.setChangesWait(nil)
    let typed = try? await phone.store.writeEdit(
      id: id, .plain("typed here"), typedOver: .text("theirs"), bringsBack: true, now: 3,
      timeZone: .gmt)
    answer.withLock { $0 = typed }
  }
  try await phone.syncToIdle()
  guard case .broughtBack = answer.withLock({ $0 }) else {
    throw DidNot("the note was not there again as the page came")
  }
  try await phone.delete(id, at: 4)
  for device in [phone, mac, phone] { try await device.syncToIdle() }
  #expect(try await phone.texts() == ["copy: theirs"])
  #expect(try await mac.texts() == ["copy: theirs"])
}
