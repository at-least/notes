// Acceptance tests for the sync recovery paths: conflicts, lost responses,
// server restores, undecryptable rows, and the store's lock guards. Like
// SyncAcceptanceTests, each enters through Sync and LocalStore's public API
// and reads back through it, with the server faked in process.
import CryptoKit
import Foundation
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

@Test func anEditConflictKeepsBothTextsAndDoesNotLoop() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    try store.setText(id: id, text: "mine v2", now: 2)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "mine v2")
    // The server's text survives in a conflict copy of the local note.
    let copies = try store.notes().filter { $0.id != id }
    #expect(copies.count == 1)
    let copy = try #require(copies.first)
    let copyText = try #require(copy.text)
    #expect(copyText.hasPrefix("Conflicted copy of “mine v2”"))
    #expect(copyText.contains("theirs"))

    // The copy uploads as its own create and the sync does not loop.
    #expect(await sync.syncNow() == .idle)
    #expect(try store.notes().count == 2)
    let row = await fake.row(id: copy.id)
    let uploaded = try #require(row?.blob)
    #expect(try NotesCrypto.decryptNote(uploaded, id: copy.id, key: key) == copy.text)
}

@Test func aLostResponseAfterTheServerAppliedAcceptsTheSameText() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "sent", now: 1)
    await fake.setLoseResponseAfterApply(true)
    #expect(await sync.syncNow() == .idle)
    await fake.setLoseResponseAfterApply(false)
    #expect(await fake.row(id: id)?.version == 1)
    #expect(try store.note(id: id)!.isDirty)

    // The retry conflicts with the very text it sent: the server already
    // holds it, so the note is accepted at that version — no duplicate, no
    // conflict copy.
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "sent")
    #expect(!note.isDirty)
    #expect(await fake.row(id: id)?.version == 1)
    #expect(try store.notes().count == 1)
    #expect(await fake.putCalls() == [id, id])
}

@Test func aDirtyNoteSurvivesThePullWhileItsPushIsRejected() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 1, deleted: false, blob: theirs)
    try store.setText(id: id, text: "mine v2", now: 2)
    await fake.setPutError(id: id, error: .badRequest)

    // The push is rejected, the note stays dirty, and the pull must not
    // overwrite the unsynced edit with the server row.
    #expect(await sync.syncNow() == .failed("“mine v2” couldn't sync. It will try again."))
    let note = try #require(try store.note(id: id))
    #expect(note.text == "mine v2")
    #expect(note.isDirty)

    await fake.setPutError(id: id, error: nil)
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 2)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "mine v2")
}

@Test func aLocallyNewerNoteWinsOverAnOlderRestoredServerRow() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    await fake.setLoseResponseAfterApply(true)
    try store.setText(id: id, text: "v2", now: 2)
    #expect(await sync.syncNow() == .idle)
    await fake.setLoseResponseAfterApply(false)
    #expect(await sync.syncNow() == .idle)
    #expect(await fake.row(id: id)?.version == 2)

    // The server comes back with the older copy under a new epoch: the local
    // text is newer, so it must survive and re-upload.
    let old = try NotesCrypto.encryptNote("v1", id: id, key: key)
    await fake.replaceEpoch("epoch-restore", rows: [(id: id, version: 1, deleted: false, blob: old)])

    #expect(await sync.syncNow() == .idle)
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "v2")
    #expect(!note.isDirty)
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 2)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "v2")
}

@Test func aServerRestoreRecreatesTheNotesItLost() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "precious", now: 1)
    #expect(await sync.syncNow() == .idle)
    await fake.replaceEpoch("epoch-restored", rows: [])

    // The new epoch resyncs from cursor 0, nothing returns, and the clean
    // uploaded note is marked for re-upload.
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id)!.isDirty)

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 1)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "precious")
    #expect(try store.note(id: id)!.isDirty == false)
}

@Test func anUndecryptableNoteFailsTheSyncAndHoldsTheCursor() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    await fake.overwriteRow(id: id, version: 1, deleted: false, blob: Data([0x07, 0x01, 0x02, 0x03]))

    #expect(await sync.syncNow() == .failed("A note couldn't be decrypted."))
    #expect(try store.notes().isEmpty)
    #expect(await fake.changeCalls() == [0])

    // The cursor never passed the unreadable row, so the retry asks for the
    // same page again.
    #expect(await sync.syncNow() == .failed("A note couldn't be decrypted."))
    #expect(await fake.changeCalls() == [0, 0])
}

@Test func aPulledLockedNoteStoresTheServersBlobVerbatim() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    let (blob, _) = try NotesCrypto.makeLockedNote(
        "secret", id: id, password: "lock password 12", iterations: 100)
    await fake.overwriteRow(id: id, version: 1, deleted: false, blob: blob)

    // Another device's locked note lands with the master key untouched: the
    // row stores verbatim, the list sees a locked note, no plaintext exists.
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.isLocked)
    #expect(note.text == nil)
    #expect(note.blob == blob)
    #expect(!note.isDirty)

    #expect(await sync.syncNow() == .idle)
    #expect(await fake.putCalls().isEmpty)
    let row = try #require(await fake.row(id: id))
    #expect(row.blob == blob)
    #expect(row.version == 1)
}

@Test func lockingTwiceThrowsAndABlobOnAnUnlockedNoteThrows() throws {
    let store = try LocalStore(path: tempStoreURL("lock-guards"))
    let id = testID()
    let other = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    try store.createNote(id: other, text: "plain", now: 2)
    let (blob, _) = try NotesCrypto.makeLockedNote(
        "secret", id: id, password: "lock password 12", iterations: 100)
    try store.lockNote(id: id, blob: blob, now: 3)

    var secondLockThrew = false
    do {
        let (relock, _) = try NotesCrypto.makeLockedNote(
            "secret", id: id, password: "lock password 12", iterations: 100)
        try store.lockNote(id: id, blob: relock, now: 4)
    } catch {
        secondLockThrew = true
    }
    #expect(secondLockThrew)

    var blobOnPlainThrew = false
    do {
        let (plain, _) = try NotesCrypto.makeLockedNote(
            "x", id: other, password: "lock password 12", iterations: 100)
        try store.setLockedBlob(id: other, blob: plain, now: 5)
    } catch {
        blobOnPlainThrew = true
    }
    #expect(blobOnPlainThrew)

    // The happy paths still work: the first blob survived, and a rewrap of
    // the open note replaces it.
    let note = try #require(try store.note(id: id))
    #expect(note.isLocked)
    #expect(note.blob == blob)
    let (rewrapped, _) = try NotesCrypto.makeLockedNote(
        "rewrapped", id: id, password: "lock password 12", iterations: 100)
    try store.setLockedBlob(id: id, blob: rewrapped, now: 6)
    #expect(try store.note(id: id)?.blob == rewrapped)
}

@Test func aRestoreDuringAnInFlightDeleteSurvivesTheAcceptedPush() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "keep", now: 1)
    #expect(await sync.syncNow() == .idle)
    let captured = try #require(try store.note(id: id))
    try store.deleteNote(id: id, now: 2)

    // The undo lands while the tombstone is in flight: the restore must
    // raise the revision past the push, or the accepted delete erases it.
    await fake.setEditDuringPut { _ in
        try? store.restoreNote(captured)
    }
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id)?.text == "keep")

    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .idle)
    // The rebased note undeletes the server row on the next push.
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(!row.deleted)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "keep")
}
