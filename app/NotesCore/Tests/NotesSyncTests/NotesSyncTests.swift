// Unit tests: they assert the store's own bookkeeping (base_version,
// revision, dirty, the pull cursor), the sync's decision tables, the errors
// the entry points throw, and the store-file migration — internals that stay
// private to the NotesSync target by design (Package.swift). The
// app-visible behaviors have their own package: NotesSyncAcceptanceTests.
import CryptoKit
import Foundation
import NotesAPI
import NotesSyncTestSupport
import SQLite3
import Testing
@testable import NotesCrypto
@testable import NotesSync

/// The device zone pinned to UTC for the whole test process, on first touch.
///
/// Conflict-copy dates render in the device's zone; Foundation's lazy first
/// read races between parallel tests, and so does any per-test
/// set-and-restore pair — one test's restore can land inside another's
/// formatter. The pin is process-wide, so no test restores it: a test
/// process owes the device no zone.
private let utcDeviceTime: Void = {
    NSTimeZone.default = NSTimeZone(forSecondsFromGMT: 0) as TimeZone
}()

@Test func editDuringUploadStaysDirty() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    await fake.setEditDuringPut { _ in
        try? store.setText(id: id, text: "typed during upload", now: 2)
    }

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed during upload")
    #expect(note.isDirty)
    #expect(note.baseVersion == 0)

    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .idle)
    let notes = try store.notes()
    #expect(notes.contains { $0.id == id && $0.text == "typed during upload" && $0.isDirty })
    #expect(
        notes.contains {
            $0.text?.hasPrefix("Conflicted copy of “typed during upload”, ") == true
                && $0.text?.contains("original") == true
        })
}

@Test func anEditDuringAConflictPushKeepsItsOwnBase() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    #expect(await sync.syncNow() == .idle)
    try store.setText(id: id, text: "typed offline", now: 2)
    let blob = try NotesCrypto.encryptNote("server text", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: blob)
    await fake.setEditDuringPut { _ in
        try? store.setText(id: id, text: "typed during the push", now: 3)
    }

    // The edit lands while the push conflicts: the note keeps its own base,
    // so the raced edit is not silently adopted onto the server version.
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed during the push")
    #expect(note.baseVersion == 1)
    #expect(note.isDirty)

    await fake.setEditDuringPut(nil)
    // The rebase leaves the note and the conflict copy dirty; each sync
    // pushes one more step, so retry until the store is clean.
    for _ in 0..<4 where try store.notes().contains(where: \.isDirty) {
        _ = await sync.syncNow()
    }
    #expect(try store.notes().allSatisfy { !$0.isDirty })
    let uploaded = try NotesCrypto.decryptNote(try #require(await fake.row(id: id)?.blob), id: id, key: key)
    #expect(uploaded == "typed during the push")
    let copies = try store.notes().filter { $0.id != id }
    #expect(!copies.isEmpty)
    #expect(copies.allSatisfy { $0.text?.contains("server text") == true })
    #expect(try store.notes().allSatisfy { !$0.isDirty })
}

@Test func conflictEditedEditedKeepsLocalTextAndAddsCopy() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    #expect(await sync.syncNow() == .idle)
    let blob = try NotesCrypto.encryptNote("server text", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: blob)
    let currentUpdatedAt = try #require(await fake.row(id: id)?.updatedAt)
    try store.setText(id: id, text: "local text", now: 2)

    #expect(await sync.syncNow() == .idle)
    let original = try #require(try store.note(id: id))
    #expect(original.text == "local text")
    #expect(original.baseVersion == 2)
    #expect(original.isDirty)
    let copy = try #require(try store.notes().first { $0.id != id })
    #expect(copy.text?.hasPrefix("Conflicted copy of “local text”, ") == true)
    #expect(copy.text?.hasSuffix("\n\nserver text") == true)
    #expect(copy.baseVersion == 0)
    #expect(copy.isDirty)
    #expect(copy.updatedAt == currentUpdatedAt)

    // The conflict copy must not loop: both notes go up on the next sync.
    #expect(await sync.syncNow() == .idle)
    let uploadedOriginal = try NotesCrypto.decryptNote(try #require(await fake.row(id: id)?.blob), id: id, key: key)
    #expect(uploadedOriginal == "local text")
    let copyID = copy.id
    let uploadedCopy = await fake.row(id: copyID)
    #expect(try NotesCrypto.decryptNote(try #require(uploadedCopy?.blob), id: copyID, key: key).hasSuffix("server text"))
}

@Test func conflictEditedDeletedLocalTextWinsAndUndeletes() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    #expect(await sync.syncNow() == .idle)
    await fake.overwriteRow(id: id, version: 2, deleted: true, blob: nil)
    try store.setText(id: id, text: "local text", now: 2)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "local text")
    #expect(note.baseVersion == 2)
    #expect(note.isDirty)

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(!row.deleted)
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "local text")
}

@Test func conflictDeletedEditedServerTextWins() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    #expect(await sync.syncNow() == .idle)
    let blob = try NotesCrypto.encryptNote("server text v2", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: blob)
    let currentUpdatedAt = try #require(await fake.row(id: id)?.updatedAt)
    try store.deleteNote(id: id, now: 2)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "server text v2")
    #expect(!note.isDeleted)
    #expect(!note.isDirty)
    #expect(note.baseVersion == 2)
    #expect(note.updatedAt == currentUpdatedAt)
    // A clean note pushes nothing: the server row stays untouched.
    #expect(Set(await fake.putCalls()) == [id])
}

@Test func lost200MakesNoConflictCopy() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "text v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    try store.setText(id: id, text: "text v2", now: 2)

    await fake.setLoseResponseAfterApply(true)
    #expect(await sync.syncNow() == .idle)
    await fake.setLoseResponseAfterApply(false)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "text v2")
    #expect(!note.isDirty)
    #expect(note.baseVersion == 2)
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 2)
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "text v2")
}

@Test func cursorSurvivesReopeningTheStore() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(1)
    let path = tempStoreURL("cursor")

    let firstStore = try LocalStore(path: path)
    let firstSync = Sync(store: firstStore, api: fake, masterKey: { key })
    for index in 0..<3 {
        let id = testID()
        await fake.overwriteRow(
            id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("note \(index)", id: id, key: key))
    }
    #expect(await firstSync.syncNow() == .idle)
    let cursor = try firstStore.pullCursor
    let cursorAfterFirst = try #require(cursor)
    #expect(cursorAfterFirst > 0)

    let reopened = try LocalStore(path: path)
    let lateID = testID()
    await fake.overwriteRow(
        id: lateID, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("late", id: lateID, key: key))
    let lateSync = Sync(store: reopened, api: fake, masterKey: { key })
    #expect(await lateSync.syncNow() == .idle)
    // The fourth call starts at the pre-reopen cursor; the extra last call
    // exists because a full page reports more=true.
    let calls = await fake.changeCalls()
    #expect(calls.first == 0)
    #expect(calls.count == 6)
    #expect(calls[3] == Int(cursorAfterFirst))
    #expect(try reopened.notes().count == 4)
    #expect(try reopened.notes().contains { $0.text == "late" })
}

@Test func restoredServerReuploadsNewerAndLostNotes() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let newerID = testID()
    let lostID = testID()
    try store.createNote(id: newerID, text: "v2 text", now: 1)
    #expect(await sync.syncNow() == .idle)
    let v2Blob = try NotesCrypto.encryptNote("v2 text", id: newerID, key: key)
    await fake.overwriteRow(id: newerID, version: 2, deleted: false, blob: v2Blob)
    try store.createNote(id: lostID, text: "lost note", now: 2)
    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try store.note(id: newerID)).baseVersion == 2)

    let oldBlob = try NotesCrypto.encryptNote("old text", id: newerID, key: key)
    await fake.replaceEpoch("epoch-2", rows: [(newerID, 1, false, oldBlob)])

    #expect(await sync.syncNow() == .idle)
    let kept = try #require(try store.note(id: newerID))
    #expect(kept.text == "v2 text")
    #expect(kept.isDirty)
    #expect(kept.baseVersion == 1)
    let recreated = try #require(try store.note(id: lostID))
    #expect(recreated.isDirty)
    #expect(recreated.baseVersion == 0)
    // The walk finished in one page, so nothing is pending: a stuck flag
    // would sweep clean notes again on every later sync.
    #expect(try store.resyncPending == false)

    #expect(await sync.syncNow() == .idle)
    let uploaded = try NotesCrypto.decryptNote(try #require(await fake.row(id: newerID)?.blob), id: newerID, key: key)
    #expect(uploaded == "v2 text")
    let row = await fake.row(id: lostID)
    #expect(try NotesCrypto.decryptNote(try #require(row?.blob), id: lostID, key: key) == "lost note")
}

@Test func undecryptableBlobEndsSyncWithoutMovingCursor() async throws {
    let key = NotesCrypto.generateMasterKey()
    let otherKey = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    await fake.overwriteRow(
        id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("opaque", id: id, key: otherKey))

    // The fake's clock starts at 1_700_000_000_000 and the overwrite is
    // its first tick: the message names that arrival, and both sides
    // format it in this process, so the equality holds at any run date.
    #expect(
        await sync.syncNow()
            == .failed(SyncMessages.decryptFailed(receivedAt: 1_700_000_000_001)))
    #expect(try store.pullCursor == nil)
    #expect(await fake.changeCalls() == [0])
}

@Test func lockingAnAlreadyLockedNoteThrows() throws {
    let store = try LocalStore(path: tempStoreURL("double-lock"))
    let id = testID()
    try store.createNote(id: id, text: "secret", now: 100)
    let blob = try NotesCrypto.makeLockedNote("secret", id: id, password: "lock password 12", iterations: 100).blob
    try store.lockNote(id: id, blob: blob, now: 200)

    #expect(throws: LocalStoreError.self) {
        try store.lockNote(id: id, blob: blob, now: 300)
    }
}

@Test func aCleanNoteBecomesLockedWhenAPulledRowCarriesALockedBlob() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "plain", now: 1)
    #expect(await sync.syncNow() == .idle)
    let (blob, _) = try NotesCrypto.makeLockedNote(
        "locked elsewhere", id: id, password: "lock password 12", iterations: 100
    )
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: blob)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.isLocked)
    #expect(note.text == nil)
    #expect(note.blob == blob)
    #expect(note.baseVersion == 2)
    #expect(!note.isDirty)
}

@Test func restoringATombstoneThePushAlreadyRemovedRecreatesTheNoteDirty() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "kept", now: 100)
    #expect(await sync.syncNow() == .idle)
    let captured = try #require(try store.note(id: id))
    try store.deleteNote(id: id, now: 200)
    // The tombstone is uploaded, so the row is gone from the store: the
    // restore recreates it from the capture.
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)

    try store.restoreNote(captured)
    let restored = try #require(try store.note(id: id))
    #expect(!restored.isDeleted)
    #expect(restored.text == "kept")
    #expect(restored.isDirty)

    // The undelete rebases onto nothing (the server row is the tombstone's,
    // deleted) and then goes up as a create.
    #expect(await sync.syncNow() == .idle)
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(!row.deleted)
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "kept")
}

// MARK: server restore rules

@Test func restoreWithAnOfflineEditRebasesToCreate() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    try store.setText(id: id, text: "v2 typed offline", now: 2)

    await fake.replaceEpoch("epoch-2", rows: [])
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "v2 typed offline")
    #expect(note.isDirty)
    #expect(note.baseVersion == 0)

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 1)
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "v2 typed offline")
}

@Test func aDirtyNoteAgainstARestoredOlderServerRowRebasesWithoutACopy() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    let v2Blob = try NotesCrypto.encryptNote("v2 text", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: v2Blob)
    #expect(await sync.syncNow() == .idle)

    // The server rolls back to version 1 while the note has a newer local
    // edit: the edit rebases onto the old version, and nothing is lost as a
    // conflict copy.
    let oldBlob = try NotesCrypto.encryptNote("old text", id: id, key: key)
    await fake.replaceEpoch("epoch-2", rows: [(id, 1, false, oldBlob)])
    try store.setText(id: id, text: "v3 typed offline", now: 2)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "v3 typed offline")
    #expect(note.baseVersion == 1)
    #expect(note.isDirty)
    #expect(try store.notes().count == 1)

    #expect(await sync.syncNow() == .idle)
    let uploaded = try NotesCrypto.decryptNote(try #require(await fake.row(id: id)?.blob), id: id, key: key)
    #expect(uploaded == "v3 typed offline")
}

// MARK: locked-note rules

@Test func pullStoresALockedRowWithoutTheMasterKeyAndKeepsSyncGreen() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    let (blob, _) = try NotesCrypto.makeLockedNote(
        "locked on another device", id: id, password: "lock password 12", iterations: 100
    )
    await fake.overwriteRow(id: id, version: 1, deleted: false, blob: blob)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.isLocked)
    #expect(note.text == nil)
    #expect(note.blob == blob)
    #expect(note.baseVersion == 1)
    #expect(!note.isDirty)
}

@Test func formatOnePullUnlocksALockedCleanNote() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    let (blob, _) = try NotesCrypto.makeLockedNote("v1", id: id, password: "lock password 12", iterations: 100)
    try store.lockNote(id: id, blob: blob, now: 2)
    #expect(await sync.syncNow() == .idle)

    let plainBlob = try NotesCrypto.encryptNote("unlocked elsewhere", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: plainBlob)
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(!note.isLocked)
    #expect(note.text == "unlocked elsewhere")
    #expect(note.blob == nil)
    #expect(note.baseVersion == 2)
    #expect(!note.isDirty)
}

@Test func lockedDirtyNoteOnAMovedServerRowRebasesWithoutAConflictCopy() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    let (firstBlob, _) = try NotesCrypto.makeLockedNote("v1", id: id, password: "lock password 12", iterations: 100)
    try store.lockNote(id: id, blob: firstBlob, now: 2)
    #expect(await sync.syncNow() == .idle)
    let (secondBlob, _) = try NotesCrypto.makeLockedNote("v2", id: id, password: "lock password 12", iterations: 100)
    try store.setLockedBlob(id: id, blob: secondBlob, now: 3)

    let serverBlob = try NotesCrypto.makeLockedNote(
        "edited elsewhere", id: id, password: "lock password 12", iterations: 100
    ).blob
    await fake.overwriteRow(id: id, version: 3, deleted: false, blob: serverBlob)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.isDirty)
    #expect(note.baseVersion == 3)
    #expect(note.blob == secondBlob)
    #expect(try store.notes().count == 1)

    #expect(await sync.syncNow() == .idle)
    #expect(await fake.row(id: id)?.blob == secondBlob)
}

@Test func anUnlockedDirtyNoteRebasesOnALockedServerRowWithoutADecryptFailure() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    // Another device locked the note; its 0x02 blob is not readable with
    // the master key.
    let (lockedBlob, _) = try NotesCrypto.makeLockedNote(
        "locked elsewhere", id: id, password: "lock password 12", iterations: 100
    )
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: lockedBlob)
    try store.setText(id: id, text: "typed offline", now: 2)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed offline")
    #expect(note.isDirty)
    #expect(note.baseVersion == 2)
    #expect(try store.notes().count == 1)

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "typed offline")
}

@Test func aLockedDirtyNoteRebasesOnAPlainServerRowWithoutAConflictCopy() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    let (firstBlob, _) = try NotesCrypto.makeLockedNote("v1", id: id, password: "lock password 12", iterations: 100)
    try store.lockNote(id: id, blob: firstBlob, now: 2)
    #expect(await sync.syncNow() == .idle)
    let (secondBlob, _) = try NotesCrypto.makeLockedNote("v2", id: id, password: "lock password 12", iterations: 100)
    try store.setLockedBlob(id: id, blob: secondBlob, now: 3)

    // Another device unlocked and edited the note: the server row now holds
    // a format-0x01 blob.
    let plainBlob = try NotesCrypto.encryptNote("unlocked elsewhere", id: id, key: key)
    await fake.overwriteRow(id: id, version: 3, deleted: false, blob: plainBlob)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.isLocked)
    #expect(note.blob == secondBlob)
    #expect(note.isDirty)
    #expect(note.baseVersion == 3)
    #expect(try store.notes().count == 1)

    #expect(await sync.syncNow() == .idle)
    #expect(await fake.row(id: id)?.blob == secondBlob)
}

@Test func setTextOnALockedNoteIsTheUnlock() throws {
    let store = try LocalStore(path: tempStoreURL("unlock-by-edit"))
    let id = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    let (blob, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "lock password 12", iterations: 100)
    try store.lockNote(id: id, blob: blob, now: 2)

    // The plaintext replaces the blob, so the locked/text pairing never
    // breaks and no plaintext of the locked form survives.
    try store.setText(id: id, text: "typed in the open", now: 3)
    let note = try #require(try store.note(id: id))
    #expect(!note.isLocked)
    #expect(note.text == "typed in the open")
    #expect(note.blob == nil)
    #expect(note.isDirty)
}

@Test func theListIsNewestEditFirst() throws {
    let store = try LocalStore(path: tempStoreURL("list-order"))
    let older = testID()
    let newer = testID()
    try store.createNote(id: older, text: "older", now: 1)
    try store.createNote(id: newer, text: "newer", now: 2)
    #expect(try store.notes().map(\.id) == [newer, older])
}

@Test func thePushUploadsOldestEditFirst() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)
    let older = testID()
    let newer = testID()
    try store.createNote(id: older, text: "older", now: 1)
    try store.createNote(id: newer, text: "newer", now: 2)

    #expect(await sync.syncNow() == .idle)
    #expect(await fake.putCalls() == [older, newer])
}

@Test func aMultipageResyncClearsItsPendingFlagWhenItFinishes() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(1)
    let (store, sync) = try makeClient(fake: fake, key: key)
    for index in 0..<2 {
        let id = testID()
        await fake.overwriteRow(
            id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("row \(index)", id: id, key: key))
    }

    // The first sync is the resync walk: its first page sets the flag, its
    // last page carries the sweep and clears it — so a crash mid-walk
    // resumes the same walk, and a finished one leaves nothing pending.
    #expect(await sync.syncNow() == .idle)
    #expect(try store.resyncPending == false)
}

@Test func aTooLargeRefusalWinsOverARejectedOneAndNamesItsNote() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)
    let large = testID()
    let malformed = testID()
    try store.createNote(id: large, text: "large", now: 1)
    try store.createNote(id: malformed, text: "malformed", now: 2)
    await fake.setPutError(id: large, error: .tooLarge)
    await fake.setPutError(id: malformed, error: .badRequest)

    // The too-large message tells the user a way out, so it wins when one
    // sync met both refusals; each name comes from its own note.
    #expect(
        await sync.syncNow() == .failed("“large” is too large to sync. Shorten it or split it."))
}

@Test func aServerProblemFailsTheSyncAndKeepsTheNoteDirty() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)
    let id = testID()
    try store.createNote(id: id, text: "kept", now: 1)
    await fake.setPutError(id: id, error: .serverError(500))

    // A give-up ends the sync loudly and loses nothing: the note stays
    // dirty on no base for the next trigger to retry.
    #expect(
        await sync.syncNow()
            == .retrying("Notes couldn't sync. The server had a problem. It will try again."))
    let note = try #require(try store.note(id: id))
    #expect(note.isDirty)
    #expect(note.baseVersion == 0)
}

// MARK: decision tables

private func makeNote(
    text: String? = "local", blob: Data? = nil, deleted: Bool = false,
    baseVersion: Int = 2, dirty: Bool = true, revision: Int = 7
) -> Note {
    Note(
        id: "local-id", text: text, updatedAt: 100, blob: blob, isDeleted: deleted,
        baseVersion: baseVersion, dirty: dirty, revision: revision)
}

private func row(version: Int, deleted: Bool, blob: Data?, updatedAt: Int = 55) -> NoteRow {
    NoteRow(id: "server-id", version: version, deleted: deleted, blob: blob, updatedAt: updatedAt)
}

@Test func thePushPlanTableMapsEveryAnswerToItsMove() {
    // The conflict-copy row formats a date; the process-wide pin keeps both
    // sides of the comparison rendering it the same.
    _ = utcDeviceTime
    let tombstone = makeNote(text: nil, blob: nil, deleted: true)
    let living = makeNote()
    let lockedBlob = Data([2, 9, 9])
    let locked = makeNote(text: nil, blob: lockedBlob)

    // Applied: a living note goes clean on its version; a tombstone's row is
    // removed — the delete landed.
    #expect(SyncDecisions.pushPlan(note: living, outcome: .applied(version: 3), server: nil, copyID: "c") == .ack(version: 3))
    #expect(SyncDecisions.pushPlan(note: tombstone, outcome: .applied(version: 3), server: nil, copyID: "c") == .remove)

    // A no-row conflict — the server lost the note: rebase onto nothing; the
    // next push creates (a living note) or lands the delete at base 0.
    #expect(
        SyncDecisions.pushPlan(note: living, outcome: .conflict(current: nil), server: nil, copyID: "c")
            == .rebase(baseVersion: 0))
    #expect(
        SyncDecisions.pushPlan(note: tombstone, outcome: .conflict(current: nil), server: nil, copyID: "c")
            == .rebase(baseVersion: 0))

    // An older server row — a delete included — is lost newer data: rebase
    // onto the older version, before any shape branch is read.
    #expect(
        SyncDecisions.pushPlan(
            note: living, outcome: .conflict(current: row(version: 1, deleted: true, blob: nil)),
            server: .text("server"), copyID: "c") == .rebase(baseVersion: 1))
    #expect(
        SyncDecisions.pushPlan(
            note: locked, outcome: .conflict(current: row(version: 1, deleted: false, blob: Data([2, 1]))),
            server: .locked(Data([2, 1])), copyID: "c") == .rebase(baseVersion: 1))

    // Both deleted: the row is removed outright.
    #expect(
        SyncDecisions.pushPlan(
            note: tombstone, outcome: .conflict(current: row(version: 2, deleted: true, blob: nil)),
            server: nil, copyID: "c") == .remove)

    // The local note against the server's delete: keep the text, rebase; the
    // next push undeletes.
    #expect(
        SyncDecisions.pushPlan(
            note: living, outcome: .conflict(current: row(version: 2, deleted: true, blob: nil)),
            server: nil, copyID: "c") == .rebase(baseVersion: 2))

    // Locked against locked: the blobs decide. Equal is the earlier upload's
    // accepted answer whose response went missing (lost 200).
    #expect(
        SyncDecisions.pushPlan(
            note: locked, outcome: .conflict(current: row(version: 2, deleted: false, blob: lockedBlob)),
            server: .locked(lockedBlob), copyID: "c") == .ack(version: 2))
    #expect(
        SyncDecisions.pushPlan(
            note: locked, outcome: .conflict(current: row(version: 2, deleted: false, blob: lockedBlob)),
            server: .locked(Data([2, 8])), copyID: "c") == .rebase(baseVersion: 2))

    // Anything against a locked row: nothing the master key can read, so
    // rebase without a copy.
    #expect(
        SyncDecisions.pushPlan(
            note: living, outcome: .conflict(current: row(version: 2, deleted: false, blob: Data([2, 5]))),
            server: .locked(Data([2, 5])), copyID: "c") == .rebase(baseVersion: 2))

    // A locked note against an ordinary readable row: no plaintext to
    // compare and no copy — the sealed blob wins, rebased.
    #expect(
        SyncDecisions.pushPlan(
            note: locked, outcome: .conflict(current: row(version: 2, deleted: false, blob: Data([1]))),
            server: .text("server"), copyID: "c") == .rebase(baseVersion: 2))

    // Lost 200 on an ordinary row: the server already holds exactly what was
    // sent.
    #expect(
        SyncDecisions.pushPlan(
            note: living, outcome: .conflict(current: row(version: 2, deleted: false, blob: Data([1]))),
            server: .text("local"), copyID: "c") == .ack(version: 2))

    // The local delete lost against an edit: the server text wins, clean.
    #expect(
        SyncDecisions.pushPlan(
            note: tombstone, outcome: .conflict(current: row(version: 2, deleted: false, blob: Data([1]))),
            server: .text("server"), copyID: "c") == .takeServer(text: "server", version: 2, editedAt: 55))

    // Both edited: the local text stays, rebased and dirty; the server text
    // survives in the conflict copy.
    #expect(
        SyncDecisions.pushPlan(
            note: living, outcome: .conflict(current: row(version: 2, deleted: false, blob: Data([1]))),
            server: .text("server"), copyID: "c")
            == .rebaseWithCopy(
                baseVersion: 2,
                copy: ConflictCopy(
                    id: "c",
                    text: SyncDecisions.conflictCopyText(localTitle: "local", serverEditedAt: 55, serverText: "server"),
                    editedAt: 55)))
}

@Test func thePullPlanTableMapsEveryRowToItsMove() {
    func folded(dirty: Bool, base: Int) -> FoldedNote {
        FoldedNote(isDirty: dirty, baseVersion: base, revision: 7)
    }

    // No local row: a tombstone is nothing; content inserts.
    #expect(SyncDecisions.pullPlan(local: nil, rowDeleted: true, rowVersion: 3) == .nothing)
    #expect(SyncDecisions.pullPlan(local: nil, rowDeleted: false, rowVersion: 3) == .insert(version: 3))

    // A dirty note is never touched by a pull — its push resolves it.
    #expect(SyncDecisions.pullPlan(local: folded(dirty: true, base: 1), rowDeleted: true, rowVersion: 3) == .nothing)
    #expect(SyncDecisions.pullPlan(local: folded(dirty: true, base: 1), rowDeleted: false, rowVersion: 3) == .nothing)

    // An older row — a delete included — lost newer data: keep the local
    // content, dirty on the older base.
    #expect(
        SyncDecisions.pullPlan(local: folded(dirty: false, base: 2), rowDeleted: true, rowVersion: 1)
            == .keepLocal(version: 1))
    #expect(
        SyncDecisions.pullPlan(local: folded(dirty: false, base: 2), rowDeleted: false, rowVersion: 1)
            == .keepLocal(version: 1))

    // At or past the base: the row wins — remove or replace.
    #expect(SyncDecisions.pullPlan(local: folded(dirty: false, base: 2), rowDeleted: true, rowVersion: 2) == .remove)
    #expect(
        SyncDecisions.pullPlan(local: folded(dirty: false, base: 2), rowDeleted: false, rowVersion: 2)
            == .replace(version: 2))
}

@Test func conflictCopyTextCarriesTheTitleTheDateAndTheServerText() {
    let text = SyncDecisions.conflictCopyText(localTitle: "Trip", serverEditedAt: 55, serverText: "server text")
    // The date is the server row's edit time in the device's local time,
    // numeric to the minute, so the shape holds in any zone.
    #expect(
        text.range(of: #"^Conflicted copy of “Trip”, \d{4}-\d{2}-\d{2} \d{2}:\d{2}\n\nserver text$"#, options: .regularExpression)
            != nil)
}

@Test func theConflictCopyDateIsTheServerEditTimeToTheMinute() {
    _ = utcDeviceTime
    // 1_700_000_000_000 ms is 2023-11-14 22:13 UTC; the copy pins it to the
    // minute so the same edit reads the same on every device.
    #expect(
        SyncDecisions.conflictCopyText(localTitle: "Trip", serverEditedAt: 1_700_000_000_000, serverText: "server text")
            == "Conflicted copy of “Trip”, 2023-11-14 22:13\n\nserver text")
}

@Test func theSyncMessagesAreByteExact() {
    #expect(SyncMessages.couldNotSync == "Notes couldn't sync. It will try again.")
    #expect(SyncMessages.serverProblem == "Notes couldn't sync. The server had a problem. It will try again.")
    // The decrypt failure names the row by its arrival; the date is the
    // locale's, so the stable words pin at the message's ends.
    let decryptFailed = SyncMessages.decryptFailed(receivedAt: 0)
    #expect(decryptFailed.hasPrefix("Notes stopped syncing on a note received "))
    #expect(decryptFailed.hasSuffix("That note couldn't be decrypted."))
    #expect(SyncMessages.tooLarge("Trip") == "“Trip” is too large to sync. Shorten it or split it.")
    #expect(SyncMessages.rejected("Trip") == "“Trip” couldn't sync. Copy its text into a new note.")
}

@Test func aNoteTitlesItselfFromItsFirstNonEmptyLine() {
    func title(_ text: String?) -> String {
        Note(id: "n", text: text, updatedAt: 0, blob: nil, isDeleted: false, baseVersion: 0, dirty: true, revision: 1)
            .title
    }
    #expect(title("first\nsecond") == "first")
    #expect(title("\n \nsecond") == "second")
    #expect(title("  spaced  \nsecond") == "spaced")
    #expect(title("") == "New Note")
    #expect(title("\n \n") == "New Note")
    // A locked note has no text; the list still needs a title.
    #expect(title(nil) == "New Note")
}

// MARK: guarded writes

@Test func aGuardedWriteWithAStaleRevisionWritesNothing() throws {
    let store = try LocalStore(path: tempStoreURL("cas"))
    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    let read = try #require(try store.note(id: id))
    try store.setText(id: id, text: "v2", now: 2)

    // The edit landed between the read and the write: every plan is dropped
    // and the note's own push resolves it.
    #expect(try store.applyPush(.ack(version: 4), note: read) == false)
    #expect(try store.applyPush(.rebase(baseVersion: 4), note: read) == false)
    #expect(try store.applyPush(.remove, note: read) == false)
    #expect(
        try store.applyPush(
            .rebaseWithCopy(baseVersion: 4, copy: ConflictCopy(id: "copy", text: "server", editedAt: 9)),
            note: read) == false)
    let after = try #require(try store.note(id: id))
    #expect(after.text == "v2")
    #expect(after.baseVersion == 0)
    #expect(after.isDirty)
    // The dropped copy plan wrote no orphan row: the plan was one
    // transaction.
    #expect(try store.note(id: "copy") == nil)

    // With the fresh read the plan applies.
    #expect(try store.applyPush(.ack(version: 4), note: after) == true)
    let caught = try #require(try store.note(id: id))
    #expect(caught.baseVersion == 4)
    #expect(!caught.isDirty)
}

@Test func syncWritesDoNotBumpTheRevisionEditorWritesDo() throws {
    let store = try LocalStore(path: tempStoreURL("revisions"))
    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(try store.note(id: id)?.revision == 1)
    try store.setText(id: id, text: "v2", now: 2)
    let edited = try #require(try store.note(id: id))
    #expect(edited.revision == 2)

    // The pull's write keeps the revision, so the engine's read stays valid
    // across it.
    try store.applyPage(
        resume: 1, epoch: "epoch",
        actions: [.replace(id: id, expectedRevision: 2, content: .text("server"), version: 5, editedAt: 3)],
        resync: .none)
    let pulled = try #require(try store.note(id: id))
    #expect(pulled.text == "server")
    #expect(pulled.baseVersion == 5)
    #expect(pulled.revision == 2)
    _ = try store.applyPush(.ack(version: 5), note: pulled)
    #expect(try store.note(id: id)?.revision == 2)

    // A write against a stale revision is skipped without an error.
    try store.applyPage(
        resume: 2, epoch: "epoch",
        actions: [.replace(id: id, expectedRevision: 99, content: .text("loser"), version: 6, editedAt: 4)],
        resync: .none)
    #expect(try store.note(id: id)?.text == "server")

    // Every editor write bumps: lock, delete, restore.
    let (blob, _) = try NotesCrypto.makeLockedNote("sealed", id: id, password: "lock password 12", iterations: 100)
    try store.lockNote(id: id, blob: blob, now: 4)
    #expect(try store.note(id: id)?.revision == 3)
    let locked = try #require(try store.note(id: id))
    try store.deleteNote(id: id, now: 5)
    let tombstone = try #require(try store.note(id: id))
    #expect(tombstone.revision == 4)
    try store.restoreNote(locked)
    #expect(try store.note(id: id)?.revision == 5)
}

@Test func theEditorRulesHoldForEveryWrite() throws {
    let store = try LocalStore(path: tempStoreURL("editor-rules"))
    let id = testID()

    // Create: dirty on no base.
    try store.createNote(id: id, text: "first", now: 1)
    let created = try #require(try store.note(id: id))
    #expect(created.baseVersion == 0)
    #expect(created.isDirty)
    try store.setText(id: id, text: "second", now: 2)
    #expect(try store.note(id: id)?.text == "second")
    #expect(try store.note(id: id)?.updatedAt == 2)

    // Lock: the plaintext leaves, the blob stays, the base does not move —
    // the server has never seen the locked blob.
    let (blob, _) = try NotesCrypto.makeLockedNote("second", id: id, password: "lock password 12", iterations: 100)
    try store.lockNote(id: id, blob: blob, now: 3)
    let lockedNote = try #require(try store.note(id: id))
    #expect(lockedNote.isLocked)
    #expect(lockedNote.text == nil)
    #expect(lockedNote.blob == blob)
    #expect(lockedNote.isDirty)
    #expect(lockedNote.baseVersion == 0)

    // Rewrap: the blob swaps, still dirty.
    let (rewrapped, _) = try NotesCrypto.makeLockedNote("rewrapped", id: id, password: "lock password 12", iterations: 100)
    try store.setLockedBlob(id: id, blob: rewrapped, now: 4)
    #expect(try store.note(id: id)?.blob == rewrapped)
    #expect(try store.note(id: id)?.isDirty == true)

    // A never-uploaded note deletes outright: no tombstone remains.
    let fresh = testID()
    try store.createNote(id: fresh, text: "gone", now: 5)
    try store.deleteNote(id: fresh, now: 6)
    #expect(try store.note(id: fresh) == nil)

    // An uploaded note becomes a content-less tombstone, absent from the
    // list.
    let uploaded = testID()
    try store.createNote(id: uploaded, text: "kept", now: 7)
    _ = try store.applyPush(.ack(version: 1), note: try #require(try store.note(id: uploaded)))
    try store.deleteNote(id: uploaded, now: 8)
    let tombstone = try #require(try store.note(id: uploaded))
    #expect(tombstone.isDeleted)
    #expect(tombstone.text == nil)
    #expect(tombstone.isDirty)
    #expect(try store.notes().map(\.id) == [id])

    // Refusals: a write naming a missing row, or on a row whose state the
    // call excludes, throws.
    #expect(throws: LocalStoreError.self) {
        try store.setText(id: "missing", text: "x", now: 1)
    }
    #expect(throws: LocalStoreError.self) {
        try store.deleteNote(id: "missing", now: 1)
    }
}

@Test func restoringBothDeleteShapesWritesTheNoteBackDirty() throws {
    let store = try LocalStore(path: tempStoreURL("restore-shapes"))

    // Shape one: the tombstone row is still there; the undo of the delete
    // writes the note captured before it back.
    let a = testID()
    try store.createNote(id: a, text: "kept", now: 1)
    _ = try store.applyPush(.ack(version: 1), note: try #require(try store.note(id: a)))
    // The undo captures the note as it stands when the delete lands: synced
    // at v1, like the list state the app's undo restores.
    let capturedA = try #require(try store.note(id: a))
    try store.deleteNote(id: a, now: 2)
    try store.restoreNote(capturedA)
    let restored = try #require(try store.note(id: a))
    #expect(!restored.isDeleted)
    #expect(restored.text == "kept")
    #expect(restored.isDirty)
    #expect(restored.baseVersion == 1)

    // Shape two: the delete push already removed the row; the undo recreates
    // it from the captured note, dirty on the captured base.
    let b = testID()
    try store.createNote(id: b, text: "gone", now: 3)
    _ = try store.applyPush(.ack(version: 1), note: try #require(try store.note(id: b)))
    let capturedB = try #require(try store.note(id: b))
    try store.deleteNote(id: b, now: 4)
    let bTombstone = try #require(try store.note(id: b))
    _ = try store.applyPush(.remove, note: bTombstone)
    #expect(try store.note(id: b) == nil)
    try store.restoreNote(capturedB)
    let recreated = try #require(try store.note(id: b))
    #expect(recreated.text == "gone")
    #expect(recreated.isDirty)
    #expect(recreated.baseVersion == 1)
}

// MARK: the schema's invariant

@Test func theSchemaRefusesRowsThatBreakTheLockingInvariant() throws {
    let path = tempStoreURL("check")
    _ = try LocalStore(path: path)
    var db: OpaquePointer?
    guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let opened = db else {
        throw LocalStoreError.sqlite("cannot reopen \(path.path) for the raw writes")
    }
    defer { sqlite3_close_v2(opened) }

    // What the code writes passes; what would break the invariant cannot
    // enter the file.
    #expect(
        sqlite3_exec(
            opened,
            "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES ('ok', 'text', NULL, 1, 0, 0, 1, 1)",
            nil, nil, nil) == SQLITE_OK)
    let refused = [
        // Text and blob together — neither unlocked nor locked.
        "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES ('x', 'text', X'02', 1, 0, 0, 1, 1)",
        // Neither — no content at all.
        "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES ('y', NULL, NULL, 1, 0, 0, 1, 1)",
        // A tombstone carrying text.
        "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES ('z', 'text', NULL, 1, 0, 1, 1, 1)",
    ]
    for sql in refused {
        #expect(sqlite3_exec(opened, sql, nil, nil, nil) != SQLITE_OK, "accepted: \(sql)")
    }
}

// MARK: the file-format migration

/// Builds a store file with raw SQL — the exact bytes an older build wrote —
/// and hands back its path for the store to open.
private func writeLegacyStore(name: String, sql: String) throws -> URL {
    let url = tempStoreURL(name)
    var db: OpaquePointer?
    guard
        sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
        let opened = db
    else {
        throw LocalStoreError.sqlite("cannot create \(url.path)")
    }
    defer { sqlite3_close_v2(opened) }
    var error: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(opened, sql, nil, nil, &error) == SQLITE_OK else {
        let message = error.map { String(cString: $0) } ?? "unknown error"
        sqlite3_free(error)
        throw LocalStoreError.sqlite(message)
    }
    return url
}

/// Reads the file's `user_version` through a second, read-only connection.
private func fileUserVersion(_ url: URL) throws -> Int {
    var db: OpaquePointer?
    guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let opened = db else {
        throw LocalStoreError.sqlite("cannot open \(url.path)")
    }
    defer { sqlite3_close_v2(opened) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(opened, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
        throw LocalStoreError.sqlite("cannot prepare user_version")
    }
    defer { sqlite3_finalize(prepared) }
    guard sqlite3_step(prepared) == SQLITE_ROW else {
        throw LocalStoreError.sqlite("cannot read user_version")
    }
    return Int(sqlite3_column_int64(prepared, 0))
}

@Test func aPreLockingFileCarriesAcrossWithItsDirtyFlags() throws {
    // The shape the first locking-era build inherited: seven columns, text
    // NOT NULL, no blob column, no version stamp.
    let url = try writeLegacyStore(
        name: "legacy-prelocking",
        sql: """
            CREATE TABLE notes (
              id           TEXT PRIMARY KEY,
              text         TEXT NOT NULL,
              deleted      INTEGER NOT NULL,
              base_version INTEGER NOT NULL,
              local_rev    INTEGER NOT NULL,
              synced_rev   INTEGER NOT NULL,
              updated_at   INTEGER NOT NULL
            );
            CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO notes VALUES ('a', 'clean', 0, 3, 2, 2, 100);
            INSERT INTO notes VALUES ('b', 'edited offline', 0, 1, 5, 2, 200);
            INSERT INTO notes VALUES ('c', 'tombstone text', 1, 4, 6, 5, 300);
            """)
    let store = try LocalStore(path: url)

    let clean = try #require(try store.note(id: "a"))
    #expect(clean.text == "clean")
    #expect(clean.baseVersion == 3)
    #expect(!clean.isDirty)
    let dirty = try #require(try store.note(id: "b"))
    #expect(dirty.text == "edited offline")
    #expect(dirty.isDirty)
    // The tombstone's content is dropped; its delete state is kept.
    let tombstone = try #require(try store.note(id: "c"))
    #expect(tombstone.isDeleted)
    #expect(tombstone.text == nil)
    #expect(tombstone.isDirty)
    // The list still holds the two living notes.
    #expect(try store.notes().count == 2)
    // The file is stamped, so the next open takes no rebuild path.
    #expect(try fileUserVersion(url) == 1)
}

@Test func aFileAnInterruptedOpenLeftAlteredCarriesItsNotes() throws {
    // A pre-locking file that a locking build ALTERed (locked, blob) and died
    // before rebuilding: the old text NOT NULL still stands, so every row it
    // carries is a plain note, and locking was impossible until now.
    let url = try writeLegacyStore(
        name: "legacy-altered",
        sql: """
            CREATE TABLE notes (
              id           TEXT PRIMARY KEY,
              text         TEXT NOT NULL,
              deleted      INTEGER NOT NULL,
              base_version INTEGER NOT NULL,
              local_rev    INTEGER NOT NULL,
              synced_rev   INTEGER NOT NULL,
              updated_at   INTEGER NOT NULL
            );
            ALTER TABLE notes ADD COLUMN locked INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE notes ADD COLUMN blob BLOB;
            CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO notes (id, text, deleted, base_version, local_rev, synced_rev, updated_at, locked, blob)
              VALUES ('m', 'kept text', 0, 2, 3, 2, 100, 0, NULL);
            """)
    let store = try LocalStore(path: url)

    let carried = try #require(try store.note(id: "m"))
    #expect(carried.text == "kept text")
    #expect(carried.baseVersion == 2)
    // The old arithmetic (local_rev 3 over synced_rev 2) marks it dirty.
    #expect(carried.isDirty)

    // The constraint that blocked locking is gone: the note stays plain, and
    // a living note can be locked at last.
    try store.createNote(id: "n", text: "plain", now: 2)
    let (blob, _) = try NotesCrypto.makeLockedNote("plain", id: "n", password: "lock password 12", iterations: 100)
    try store.lockNote(id: "n", blob: blob, now: 3)
    #expect(try store.note(id: "n")?.isLocked == true)
}

@Test func theCurrentShapeFileCarriesAcrossWithItsCursorRenamed() throws {
    // Yesterday's file: nine columns with locked blobs and tombstone content,
    // no version stamp, the resume point under its old name.
    let url = try writeLegacyStore(
        name: "legacy-current",
        sql: """
            CREATE TABLE notes (
              id           TEXT PRIMARY KEY,
              text         TEXT,
              deleted      INTEGER NOT NULL,
              base_version INTEGER NOT NULL,
              local_rev    INTEGER NOT NULL,
              synced_rev   INTEGER NOT NULL,
              updated_at   INTEGER NOT NULL,
              locked       INTEGER NOT NULL DEFAULT 0,
              blob         BLOB
            );
            CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO notes VALUES ('k', 'clean', 0, 3, 2, 2, 100, 0, NULL);
            INSERT INTO notes VALUES ('m', NULL, 0, 2, 3, 3, 200, 1, X'0201020304');
            INSERT INTO notes VALUES ('t', 'old text', 1, 4, 6, 5, 300, 0, NULL);
            INSERT INTO sync_state VALUES ('cursor', '42');
            INSERT INTO sync_state VALUES ('epoch', 'epoch-9');
            """)
    let store = try LocalStore(path: url)

    let clean = try #require(try store.note(id: "k"))
    #expect(clean.text == "clean")
    #expect(!clean.isDirty)
    let locked = try #require(try store.note(id: "m"))
    #expect(locked.isLocked)
    #expect(locked.blob == Data([2, 1, 2, 3, 4]))
    #expect(!locked.isDirty)
    let tombstone = try #require(try store.note(id: "t"))
    #expect(tombstone.isDeleted)
    #expect(tombstone.text == nil)
    #expect(tombstone.isDirty)
    // The resume point survives the rename; no resync is pending.
    #expect(try store.pullCursor == 42)
    #expect(try store.pullEpoch == "epoch-9")
    #expect(try store.resyncPending == false)
    #expect(try fileUserVersion(url) == 1)
}
