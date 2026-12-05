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
    // The tombstone is no note to leave: a second leaving writes nothing and says so.
    #expect(try !store.discardEmptyNote(id: id, now: 3))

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

@Test func setTextOnALockedNoteWritesNothingAndTheBlobStands() throws {
    let store = try LocalStore(path: tempStoreURL("text-on-locked"))
    let id = testID()
    try store.createNote(id: id, text: "secret", now: 100)
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try lockNote(store, id, blob: blob, now: 200)

    #expect(try store.setText(id: id, text: "typed over the lock", now: 300) == false)
    let note = try #require(try store.note(id: id))
    #expect(note.isLocked)
    #expect(note.text == nil)
    #expect(note.blob == blob)
    #expect(note.updatedAt == 200)
}

/// The lock seals the text the row holds when it runs, not a text read earlier.
@Test func sealingAPlainNoteSealsTheTextTheRowHoldsWhenItRuns() throws {
    let store = try LocalStore(path: tempStoreURL("seal-latest"))
    let id = testID()
    try store.createNote(id: id, text: "first", now: 1)
    let key = try makeLockedNoteData("", id: id, password: "lock password 12").key
    try store.setText(id: id, text: "typed since", now: 2)

    #expect(try store.sealPlainNote(id: id, now: 3) { try NotesCrypto.sealLockedNote($0, id: id, key: key) })
    let note = try #require(try store.note(id: id))
    #expect(note.isLocked)
    #expect(note.text == nil)
    #expect(note.isDirty)
    #expect(note.updatedAt == 3)
    let blob = try #require(note.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, id: id, password: "lock password 12").text == "typed since")
}

/// A locked row, a tombstone and a missing row are no plain note to seal: nothing is written and nothing sealed.
@Test func sealingSealsNothingOnALockedRowATombstoneOrAMissingRow() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)
    let locked = testID()
    let deleted = testID()
    try store.createNote(id: locked, text: "secret", now: 1)
    try store.createNote(id: deleted, text: "going", now: 1)
    let (blob, noteKey) = try makeLockedNoteData("secret", id: locked, password: "lock password 12")
    try lockNote(store, locked, blob: blob, now: 2)
    // Uploaded first, so its delete leaves a tombstone.
    #expect(await sync.syncNow() == .idle)
    try store.deleteNote(id: deleted, now: 3)

    for id in [locked, deleted, testID()] {
        #expect(
            try store.sealPlainNote(id: id, now: 4) { text in
                Issue.record("the seal was handed \(text) for a row that is no plain note")
                return try NotesCrypto.sealLockedNote(text, id: id, key: noteKey)
            } == false)
    }
    #expect(try store.note(id: locked)?.blob == blob)
    #expect(try store.note(id: locked)?.updatedAt == 2)
    #expect(try store.notes().map(\.id) == [locked])
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: deleted) == nil)
    #expect(await fake.row(id: deleted)?.deleted == true)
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

/// One signal, awaited by as many callers as like: how a test waits for an actor to get somewhere.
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

    /// No arrival within `seconds` counts as one, so a sync that never reaches the hook fails the test instead of hanging it.
    func giveUp(after seconds: Double) {
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            send()
        }
    }
}

/// The held sync, the second caller and what each was handed.
private struct SecondCallerRun {
    let held: String
    let late: String
    /// The first caller's status and the waiting caller's.
    let statuses: (SyncStatus, SyncStatus)
    let fake: FakeNotesAPI
    let store: LocalStore
}

/// Holds one sync inside its first `changes`, types a note meanwhile, calls `syncNow` a second time and releases.
///
/// A caller that reaches `Sync` while a sync runs is parked inside it, and nothing outside can see that. So the
/// scenario certifies it instead: the late note is refused, the held run ends idle and the rerun ends failed, and
/// the first caller is handed the rerun's status only when the second caller arrived while the first was held.
/// When the scheduler ran the second caller after the held sync had ended, nothing was exercised and nil comes
/// back for the caller to try again.
private func aSecondCallerDuringAHeldSync() async throws -> SecondCallerRun? {
    for _ in 0..<3 {
        let key = NotesCrypto.generateMasterKey()
        let fake = FakeNotesAPI()
        await fake.setKeyring(try makeKeyringData(key: key))
        let gate = ChangesGate()
        let arrival = Arrival()
        await arrival.giveUp(after: 10)
        await fake.setChangesWait {
            await arrival.send()
            await gate.wait()
        }
        let (store, sync) = try makeClient(fake: fake, key: key)

        let held = testID()
        try store.createNote(id: held, text: "held", now: 1)
        let late = testID()
        await fake.setPutError(id: late, error: .tooLarge)

        let first = Task { await sync.syncNow() }
        await arrival.wait()
        try store.createNote(id: late, text: "typed during the sync", now: 2)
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
        "in 3 tries no second caller reached the sync while it was held (or the sync never asked for its first page)")
}

/// A second caller waits for the running sync, and one more sync runs for it: the edit made during the first sync
/// is pushed as soon as that one ends, not at the next launch, activation or edit.
@Test func aSecondSyncWhileOneRunsWaitsForItAndOneMoreRuns() async throws {
    let run = try await requireASecondCallerDuringAHeldSync()

    // One pull for the held sync, one for the run the second caller waited for; the late edit was pushed in
    // that run.
    #expect(await run.fake.changeCalls() == [0, 1])
    #expect(await run.fake.putCalls() == [run.held, run.late])
    #expect(try #require(try run.store.note(id: run.held)).isDirty == false)
}

/// A waiting caller is handed the status of the sync that ran for it, and so is the caller that was held.
@Test func aWaitingCallerGetsTheStatusOfTheSyncThatRanForIt() async throws {
    let run = try await requireASecondCallerDuringAHeldSync()

    let refusal = "“typed during the sync” is too large to sync. Shorten it or split it."
    #expect(run.statuses.0 == .failed(refusal))
    #expect(run.statuses.1 == .failed(refusal))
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
/// writes nothing for it — a just-edited note does not move in the list by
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

/// An edit moves its note to the top of the list: the edit time is the edit's.
@Test func anEditMovesTheNoteToTheTopOfTheList() throws {
    let store = try LocalStore(path: tempStoreURL("edit-order"))
    let a = testID()
    let b = testID()
    try store.createNote(id: a, text: "older", now: 100)
    try store.createNote(id: b, text: "newer", now: 200)

    try store.setText(id: a, text: "edited", now: 300)

    #expect(try store.notes().map(\.id) == [a, b])
    #expect(try store.note(id: a)?.updatedAt == 300)
}

/// A write that names a note the store no longer holds is refused, not dropped: the editor says so.
@Test func aWriteToANoteThatIsGoneIsRefused() throws {
    let store = try LocalStore(path: tempStoreURL("missing-note"))
    let id = testID()
    try store.createNote(id: id, text: "temp", now: 1)
    try store.deleteNote(id: id, now: 2)

    #expect(throws: (any Error).self) { try store.setText(id: id, text: "typed", now: 3) }
    #expect(throws: (any Error).self) { try store.deleteNote(id: id, now: 4) }
}

/// A never-uploaded note deleted while an earlier note uploads is gone when its turn comes: the push sends
/// nothing for it and the sync stays idle.
@Test func aNeverUploadedNoteDeletedDuringThePushSendsNothing() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let first = testID()
    let deleted = testID()
    try store.createNote(id: first, text: "first", now: 1)
    try store.createNote(id: deleted, text: "temp", now: 2)
    await fake.setEditDuringPut { id in
        guard id == first else { return }
        do {
            try store.deleteNote(id: deleted, now: 3)
        } catch {
            Issue.record("the delete during the earlier upload failed: \(error)")
        }
    }

    #expect(await sync.syncNow() == .idle)
    #expect(await fake.putCalls() == [first])
    #expect(try store.note(id: deleted) == nil)

    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .idle)
    #expect(await fake.putCalls() == [first])
}

/// A delete made while the note's own upload is in flight is still uploaded: the push's answer does not mark the tombstone clean.
///
/// Here the upload is the note's lock, so the delete meets a locked row on the server.
@Test func aDeleteDuringItsOwnUploadIsStillUploaded() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    #expect(await sync.syncNow() == .idle)
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try lockNote(store, id, blob: blob, now: 2)
    await fake.setEditDuringPut { _ in
        do {
            try store.deleteNote(id: id, now: 3)
        } catch {
            Issue.record("the delete during the upload failed: \(error)")
        }
    }

    #expect(await sync.syncNow() == .idle)
    #expect(try store.notes().isEmpty)
    // The tombstone is still to upload: the accepted lock did not mark it clean.
    #expect(try #require(try store.note(id: id)).isDirty)

    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .idle)
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)
    #expect(await fake.row(id: id)?.deleted == true)
}

/// A delete made while the upload of the note's own edit is in flight stays
/// deleted.
///
/// The push's answer is refused by the guard, and the tombstone takes the
/// version the server applied, so its next push is a delete the server
/// accepts. On the old base it would meet this device's own upload as
/// another device's edit, and an edit wins over a delete: the note would come back.
@Test func aDeleteDuringTheUploadOfItsOwnEditStillDeletes() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    try store.setText(id: id, text: "v2", now: 2)
    await fake.setEditDuringPut { _ in
        do {
            try store.deleteNote(id: id, now: 3)
        } catch {
            Issue.record("the delete during the upload failed: \(error)")
        }
    }

    #expect(await sync.syncNow() == .idle)
    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .idle)
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)
    #expect(await fake.row(id: id)?.deleted == true)
}

/// A never-uploaded note deleted while its own first upload is in flight stays deleted: the server took the
/// create, so the device owes it a delete and the same sync's pull does not bring the note back.
@Test func aNeverUploadedNoteDeletedDuringItsOwnFirstUploadStaysDeleted() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "typed", now: 1)
    await fake.setEditDuringPut { _ in
        do {
            try store.deleteNote(id: id, now: 2)
        } catch {
            Issue.record("the delete during the first upload failed: \(error)")
        }
    }

    #expect(await sync.syncNow() == .idle)
    await fake.setEditDuringPut(nil)
    #expect(try store.notes().map(\.id) == [])
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)
    #expect(await fake.row(id: id)?.deleted == true)
}

/// A lock made while the note's own upload is in flight is still uploaded: the push's answer does not mark the
/// sealed row clean, and the server ends by holding the blob, not the text.
@Test func aLockDuringItsOwnUploadIsStillUploaded() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    #expect(await sync.syncNow() == .idle)
    try store.setText(id: id, text: "secret v2", now: 2)
    let (blob, _) = try makeLockedNoteData("secret v2", id: id, password: "lock password 12")
    await fake.setEditDuringPut { _ in
        do {
            try lockNote(store, id, blob: blob, now: 3)
        } catch {
            Issue.record("the lock during the upload failed: \(error)")
        }
    }

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.isLocked)
    #expect(note.isDirty)

    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .idle)
    #expect(await sync.syncNow() == .idle)
    #expect(await fake.row(id: id)?.blob == blob)
    #expect(try #require(try store.note(id: id)).isDirty == false)
}

/// A blob write on a tombstone lands nothing and throws nothing: a delete is no lock to replace.
@Test func aBlobWriteOnATombstoneLandsNothing() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    #expect(await sync.syncNow() == .idle)
    try store.deleteNote(id: id, now: 2)
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")

    #expect(try store.sealPlainNote(id: id, now: 3) { _ in blob } == false)

    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)
    #expect(await fake.row(id: id)?.deleted == true)
}

/// An undo after the delete has uploaded recreates the note, and the next sync uploads it.
@Test func anUndoAfterTheDeleteUploadedRecreatesTheNoteAndTheNextSyncUploadsIt() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "keep", now: 1)
    #expect(await sync.syncNow() == .idle)
    let captured = try #require(try store.note(id: id))
    try store.deleteNote(id: id, now: 2)
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)

    try store.restoreNote(captured)
    let restored = try #require(try store.note(id: id))
    #expect(restored.text == "keep")
    #expect(restored.isDirty)

    // The push first meets the delete the server holds, rebases onto it, and the next one un-deletes.
    #expect(await sync.syncNow() == .idle)
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(!row.deleted)
    #expect(try #require(try store.note(id: id)).isDirty == false)
}
