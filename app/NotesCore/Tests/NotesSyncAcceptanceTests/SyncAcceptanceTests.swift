// Acceptance tests for NotesSync: each enters through Sync and LocalStore's
// public API and reads back through it, with the server faked in process
// (FakeNotesAPI, NotesSyncTestSupport). The gate holds this package to the
// entry points and the fixtures: its imports are plain, and it never opens
// the store file — a redesign of the store's own bookkeeping cannot break
// these tests.
import CryptoKit
import Foundation
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

private struct UnreadableKeyError: Error {}

@Test func offlineEditsQueueAndUploadInOneSync() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    await fake.setNetworkDown(true)
    // Fixed ids so the push order (oldest edit first) differs from the id order.
    let first = "zzz-oldest-edit"
    let second = "aaa-newest-edit"
    try store.createNote(id: first, text: "first", now: 1)
    try store.createNote(id: second, text: "second", now: 2)

    #expect(await sync.syncNow() == .idle)
    #expect(try store.notes().allSatisfy(\.isDirty))
    #expect(await fake.putCalls().isEmpty)

    await fake.setNetworkDown(false)
    #expect(await sync.syncNow() == .idle)
    #expect(await fake.putCalls() == [first, second])
    #expect(try store.notes().allSatisfy { !$0.isDirty })
    for (id, text) in [(first, "first"), (second, "second")] {
        let row = try #require(await fake.row(id: id))
        let uploaded = try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key)
        #expect(uploaded == text)
    }
}

@Test func pagingWalksEveryPage() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(2)
    let (store, sync) = try makeClient(fake: fake, key: key)

    var ids: [String] = []
    for index in 0..<5 {
        let id = testID()
        ids.append(id)
        await fake.overwriteRow(
            id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("note \(index)", id: id, key: key))
    }

    #expect(await sync.syncNow() == .idle)
    let texts = try store.notes().compactMap(\.text).sorted()
    #expect(texts == (0..<5).map { "note \($0)" })
    #expect(await fake.changeCalls() == [0, 2, 4])
}

@Test func aReopenedStoreDoesNotRepullRowsItsCursorAlreadyCovers() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(2)
    let path = tempStoreURL("cursor-advance")

    let first = try LocalStore(path: path)
    let firstSync = Sync(store: first, api: fake, masterKey: { key })
    for index in 0..<3 {
        let id = testID()
        await fake.overwriteRow(
            id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("note \(index)", id: id, key: key))
    }
    #expect(await firstSync.syncNow() == .idle)
    // The last page (one row, more=false) leaves the cursor at its end.
    #expect(await fake.changeCalls() == [0, 2])

    // Reopening and syncing with nothing new on the server asks for only the
    // page after the cursor — not the last page's rows again.
    let reopened = try LocalStore(path: path)
    let reopenedSync = Sync(store: reopened, api: fake, masterKey: { key })
    #expect(await reopenedSync.syncNow() == .idle)
    #expect(await fake.changeCalls() == [0, 2, 3])
    #expect(try reopened.notes().count == 3)
}

@Test func neverUploadedDeletedNoteSendsNothing() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "temp", now: 1)
    try store.deleteNote(id: id, now: 2)
    #expect(try store.note(id: id) == nil)

    #expect(await sync.syncNow() == .idle)
    #expect(await fake.putCalls().isEmpty)
}

@Test func tombstoneDeleteRemovesRowAfterAcceptedPush() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    #expect(await sync.syncNow() == .idle)
    try store.deleteNote(id: id, now: 2)

    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)
    let row = try #require(await fake.row(id: id))
    #expect(row.deleted)
    #expect(row.blob == nil)
}

/// An empty note left before its first upload is gone outright, and the
/// next sync has nothing to send for it.
@Test func discardingAnEmptyNoteNeverUploadedRemovesTheRowAndSendsNothing() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "", now: 1)
    #expect(try store.discardEmptyNote(id: id, now: 2))
    #expect(try store.note(id: id) == nil)
    // Gone already: a second leaving (the launch's sweep) writes nothing and
    // throws nothing.
    #expect(try !store.discardEmptyNote(id: id, now: 3))

    #expect(await sync.syncNow() == .idle)
    #expect(await fake.putCalls().isEmpty)
}

/// An empty note the server already holds is left as a tombstone, and the
/// next sync pushes the delete: no device keeps a row nobody wrote.
@Test func discardingAnUploadedEmptyNoteLeavesATombstoneTheNextSyncPushes() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "", now: 1)
    #expect(await sync.syncNow() == .idle)
    #expect(await fake.row(id: id) != nil)

    #expect(try store.discardEmptyNote(id: id, now: 2))
    #expect(try store.notes().isEmpty)

    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)
    let row = try #require(await fake.row(id: id))
    #expect(row.deleted)
    #expect(row.blob == nil)
}

@Test func discardingWritesNothingForANoteWithText() throws {
    let store = try LocalStore(path: tempStoreURL("discard-text"))
    let id = testID()
    try store.createNote(id: id, text: "kept", now: 1)
    #expect(try !store.discardEmptyNote(id: id, now: 2))
    let note = try #require(try store.note(id: id))
    #expect(note.text == "kept")
    #expect(note.updatedAt == 1)
}

@Test func discardingWritesNothingForALockedNote() throws {
    let store = try LocalStore(path: tempStoreURL("discard-locked"))
    let id = testID()
    try store.createNote(id: id, text: "secret", now: 100)
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try lockNote(store, id, blob: blob, now: 200)

    #expect(try !store.discardEmptyNote(id: id, now: 300))
    let note = try #require(try store.note(id: id))
    #expect(note.isLocked)
    #expect(note.blob == blob)
    #expect(note.updatedAt == 200)
}

@Test func aDeleteRacingAServerDeleteRemovesTheLocalRow() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    #expect(await sync.syncNow() == .idle)
    await fake.overwriteRow(id: id, version: 2, deleted: true, blob: nil)
    try store.deleteNote(id: id, now: 2)

    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)
    #expect(await fake.row(id: id)?.deleted == true)
}

@Test func changedKeyIDStopsSyncAndAsksToUnlock() async throws {
    let keychainKey = NotesCrypto.generateMasterKey()
    let currentKey = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: currentKey))
    let (store, sync) = try makeClient(fake: fake, key: keychainKey)

    let id = testID()
    try store.createNote(id: id, text: "typed offline", now: 1)

    #expect(await sync.syncNow() == .needsUnlock)
    #expect(await fake.putCalls().isEmpty)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed offline")
    #expect(note.isDirty)
}

/// The two stops that keep the Keychain item, through the sync's entry
/// point.
///
/// A keyring that does not parse, and a Keychain read that fails. Neither is `.needsUnlock`, which the app answers by
/// deleting the item.
@Test func anUnreadableKeyringStopsTheSyncWithItsOwnMessage() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(Data("not a keyring".utf8))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "stays dirty", now: 1)

    let sentence =
        "The server's password record is damaged. "
        + "Notes can't sync, lock, unlock or change a password until it is repaired."
    #expect(await sync.syncNow() == .failed(sentence))
    #expect(await fake.putCalls().isEmpty)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "stays dirty")
    #expect(note.isDirty)
}

@Test func aKeychainReadThatFailsStopsTheSyncWithItsOwnMessage() async throws {
    let fake = FakeNotesAPI(epoch: "epoch-1")
    let store = try LocalStore(path: tempStoreURL("keychain-unreadable"))
    let sync = Sync(store: store, api: fake, masterKey: { throw KeychainReadFailure.keychainUnreadable })
    let id = testID()
    try store.createNote(id: id, text: "typed", now: 1)

    #expect(
        await sync.syncNow() == .failed("Notes can't read its key in the Keychain. Unlock the device and try again."))
    #expect(await fake.changeCalls().isEmpty)
}

@Test func setTextOnALockedNoteReplacesTheBlobWithThePlaintext() throws {
    let store = try LocalStore(path: tempStoreURL("unlock"))
    let id = testID()
    try store.createNote(id: id, text: "secret", now: 100)
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try lockNote(store, id, blob: blob, now: 200)

    try store.setText(id: id, text: "typed after unlock", now: 300)
    let note = try #require(try store.note(id: id))
    #expect(!note.isLocked)
    #expect(note.text == "typed after unlock")
    #expect(note.blob == nil)
    #expect(note.isDirty)
}

@Test func deletingALockedNoteSendsABloblessTombstone() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    #expect(await sync.syncNow() == .idle)
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try lockNote(store, id, blob: blob, now: 2)
    try store.deleteNote(id: id, now: 3)

    // The server stores no blob on a deleted row.
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(row.deleted)
    #expect(row.blob == nil)
    #expect(try store.note(id: id) == nil)
}

@Test func aLockedBlobTheServerAlreadyHoldsIsAcceptedAfterALostResponse() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    #expect(await sync.syncNow() == .idle)
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try lockNote(store, id, blob: blob, now: 2)
    await fake.setLoseResponseAfterApply(true)
    #expect(await sync.syncNow() == .idle)
    await fake.setLoseResponseAfterApply(false)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(!note.isDirty)
    #expect(note.blob == blob)
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 2)
    #expect(row.blob == blob)
    #expect(try store.notes().count == 1)
}

@Test func restoreOfALockedNoteKeepsTheLockedPairingAndReuploadsTheBlob() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    #expect(await sync.syncNow() == .idle)
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try lockNote(store, id, blob: blob, now: 2)
    let captured = try #require(try store.note(id: id))
    try store.deleteNote(id: id, now: 3)
    try store.restoreNote(captured)

    let restored = try #require(try store.note(id: id))
    #expect(restored.isLocked)
    #expect(restored.text == nil)
    #expect(restored.blob == blob)
    #expect(restored.isDirty)

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(row.blob == blob)
    #expect(try store.notes().count == 1)
}

@Test func storeListsNewestFirst() throws {
    let store = try LocalStore(path: tempStoreURL("order"))
    let a = testID()
    let b = testID()
    try store.createNote(id: a, text: "older", now: 100)
    try store.createNote(id: b, text: "newer", now: 200)
    #expect(try store.notes().map(\.id) == [b, a])
}

@Test func syncWithoutAUsableKeyStopsBeforeAnyRequest() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()

    let lockedStore = try LocalStore(path: tempStoreURL("locked"))
    let locked = Sync(store: lockedStore, api: fake, masterKey: { nil })
    #expect(await locked.syncNow() == .needsUnlock)
    #expect(await fake.changeCalls().isEmpty)

    let noKeyring = FakeNotesAPI(epoch: "epoch-1")
    let freshStore = try LocalStore(path: tempStoreURL("fresh-server"))
    let fresh = Sync(store: freshStore, api: noKeyring, masterKey: { key })
    #expect(await fresh.syncNow() == .needsUnlock)
    #expect(await noKeyring.changeCalls().isEmpty)
}

@Test func aMasterKeyThatCannotBeReadFailsTheSync() async throws {
    let fake = FakeNotesAPI(epoch: "epoch-1")
    let store = try LocalStore(path: tempStoreURL("key-error"))
    let sync = Sync(store: store, api: fake, masterKey: { throw UnreadableKeyError() })

    #expect(await sync.syncNow() == .retrying("Notes couldn't sync. It will try again."))
    #expect(await fake.changeCalls().isEmpty)
}

/// A second caller waits for the running sync, and one more sync runs for
/// it: the edit made during the first sync is pushed as soon as that one
/// ends, not at the next launch, activation or edit.
@Test func aSecondSyncWhileOneRunsWaitsForItAndOneMoreRuns() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let gate = ChangesGate()
    await fake.setChangesWait { await gate.wait() }
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "queued", now: 1)

    let first = Task { await sync.syncNow() }
    // The ordering point is the first sync entering changes(); the deadline
    // keeps a dead-request regression a failure, not a hang.
    var entered = false
    for _ in 0..<400 {
        if await !fake.changeCalls().isEmpty {
            entered = true
            break
        }
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(entered, "the first sync never called changes within 2 s")
    // The edit lands while the first sync is in flight, then a second
    // trigger fires.
    let late = testID()
    try store.createNote(id: late, text: "typed during the sync", now: 2)
    let second = Task { await sync.syncNow() }
    await gate.release()
    #expect(await first.value == .idle)
    #expect(await second.value == .idle)
    // One pull for the first sync, one for the run the second caller waited
    // for; the late edit went up in that run, not at the next trigger.
    #expect(await fake.changeCalls() == [0, 1])
    #expect(await fake.putCalls() == [id, late])
    #expect(try store.notes().allSatisfy { !$0.isDirty })
    let uploaded = try #require(await fake.row(id: late)?.blob)
    #expect(try NotesCrypto.decryptNote(uploaded, id: late, key: key) == "typed during the sync")
}

@Test func rejectedNoteMarksFailedAndOthersStillUpload() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let tooLargeID = testID()
    let badRequestID = testID()
    try store.createNote(id: tooLargeID, text: "too large", now: 1)
    try store.createNote(id: badRequestID, text: "bad request", now: 2)

    await fake.setPutError(id: tooLargeID, error: .tooLarge)
    #expect(await sync.syncNow() == .failed("“too large” is too large to sync. Shorten it or split it."))
    #expect(try #require(try store.note(id: tooLargeID)).isDirty)
    let badRow = try #require(await fake.row(id: badRequestID))
    #expect(try NotesCrypto.decryptNote(try #require(badRow.blob), id: badRequestID, key: key) == "bad request")

    await fake.setPutError(id: tooLargeID, error: nil)
    try store.setText(id: badRequestID, text: "bad request v2", now: 3)
    await fake.setPutError(id: badRequestID, error: .badRequest)
    #expect(await sync.syncNow() == .failed("“bad request v2” couldn't sync. Copy its text into a new note."))
    #expect(try #require(try store.note(id: badRequestID)).isDirty)
    let largeRow = try #require(await fake.row(id: tooLargeID))
    #expect(try NotesCrypto.decryptNote(try #require(largeRow.blob), id: tooLargeID, key: key) == "too large")

    await fake.setPutError(id: badRequestID, error: nil)
    #expect(await sync.syncNow() == .idle)
    #expect(try store.notes().allSatisfy { !$0.isDirty })
}

/// The 413's message names the too-large note even when a 400 failed
/// earlier in the same push: each message must tell the truth about its
/// own note, and the 413's way out wins.
@Test func aTooLargeAndABadRequestNoteNameTheTooLargeOne() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let badRequestID = testID()
    let tooLargeID = testID()
    try store.createNote(id: badRequestID, text: "bad request", now: 1)
    try store.createNote(id: tooLargeID, text: "too large", now: 2)
    await fake.setPutError(id: badRequestID, error: .badRequest)
    await fake.setPutError(id: tooLargeID, error: .tooLarge)

    #expect(await sync.syncNow() == .failed("“too large” is too large to sync. Shorten it or split it."))
    #expect(try #require(try store.note(id: badRequestID)).isDirty)
    #expect(try #require(try store.note(id: tooLargeID)).isDirty)
}

@Test func aServerErrorDuringPushReportsTheServerProblem() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "queued", now: 1)
    await fake.setPutError(id: id, error: .serverError(500))

    #expect(await sync.syncNow() == .retrying("Notes couldn't sync. The server had a problem. It will try again."))
    #expect(try #require(try store.note(id: id)).isDirty)

    await fake.setPutError(id: id, error: nil)
    #expect(await sync.syncNow() == .idle)
}

@Test func pulledDeleteRemovesTheLocalRow() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    #expect(await sync.syncNow() == .idle)

    await fake.overwriteRow(id: id, version: 2, deleted: true, blob: nil)
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)
    // The pull alone resolved the delete: the single put is the create.
    #expect(await fake.putCalls() == [id])
}

@Test func editAfterARebasedPushStaysDirty() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    #expect(await sync.syncNow() == .idle)

    // A pull that took the server's row must leave the note clean on that
    // version: each later edit then goes up as the next version, not as a
    // conflict.
    try store.setText(id: id, text: "v3", now: 2)
    #expect(await sync.syncNow() == .idle)
    try store.setText(id: id, text: "v4", now: 3)
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 4)
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "v4")
}

@Test func lockedPushUploadsTheStoredBlobVerbatim() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    #expect(await sync.syncNow() == .idle)
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try lockNote(store, id, blob: blob, now: 2)

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(row.blob == blob)
    #expect(try NotesCrypto.unlockLockedNote(try #require(row.blob), id: id, password: "lock password 12").text == "secret")
    let note = try #require(try store.note(id: id))
    #expect(!note.isDirty)
}

/// The device's own upload keeps the device's edit time: a clean note
/// already on the row's version is that upload come back, and the pull
/// writes nothing for it — a just-edited note no longer moves in the list by
/// the clock difference.
@Test func theDevicesOwnUploadKeepsItsEditTime() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "typed", now: 5)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(!note.isDirty)
    #expect(note.updatedAt == 5)
    let row = try #require(await fake.row(id: id))
    #expect(row.updatedAt != 5)
}

/// A page that says more and does not advance would be asked for forever;
/// the sync ends as a server problem instead.
@Test func aPageThatNeverAdvancesEndsTheSyncAsAServerProblem() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    // A page size of zero makes every page empty, `more` true and `next`
    // equal to the `since` asked for.
    await fake.setMaxPageSize(0)
    let (_, sync) = try makeClient(fake: fake, key: key)

    #expect(
        await sync.syncNow()
            == .retrying("Notes couldn't sync. The server had a problem. It will try again."))
    #expect(await fake.changeCalls() == [0])
}
