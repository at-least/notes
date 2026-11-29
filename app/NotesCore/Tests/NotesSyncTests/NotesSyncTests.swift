// Unit tests: they assert the store's own bookkeeping (base_version,
// local_rev, synced_rev, the pull cursor), the errors the entry points
// throw, and the store-file migration — internals that stay private to the
// NotesSync target by design (Package.swift). The app-visible behaviors
// have their own package: NotesSyncAcceptanceTests.
import CryptoKit
import Foundation
import NotesCrypto
import NotesSyncTestSupport
import SQLite3
import Testing
@testable import NotesSync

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
    let uploaded = try NotesCrypto.decryptNote(await fake.row(id: id)!.blob!, id: id, key: key)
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
    let currentUpdatedAt = await fake.row(id: id)!.updatedAt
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
    let uploadedOriginal = try NotesCrypto.decryptNote(await fake.row(id: id)!.blob!, id: id, key: key)
    #expect(uploadedOriginal == "local text")
    let copyID = copy.id
    let uploadedCopy = await fake.row(id: copyID)
    #expect(try NotesCrypto.decryptNote(uploadedCopy!.blob!, id: copyID, key: key).hasSuffix("server text"))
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
    let row = await fake.row(id: id)!
    #expect(!row.deleted)
    #expect(try NotesCrypto.decryptNote(row.blob!, id: id, key: key) == "local text")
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
    let currentUpdatedAt = await fake.row(id: id)!.updatedAt
    try store.deleteNote(id: id, now: 2)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "server text v2")
    #expect(!note.deleted)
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
    let row = await fake.row(id: id)!
    #expect(row.version == 2)
    #expect(try NotesCrypto.decryptNote(row.blob!, id: id, key: key) == "text v2")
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
    #expect(try store.note(id: newerID)!.baseVersion == 2)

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

    #expect(await sync.syncNow() == .idle)
    let uploaded = try NotesCrypto.decryptNote(await fake.row(id: newerID)!.blob!, id: newerID, key: key)
    #expect(uploaded == "v2 text")
    let row = await fake.row(id: lostID)
    #expect(try NotesCrypto.decryptNote(row!.blob!, id: lostID, key: key) == "lost note")
}

@Test func anEditDuringADeleteConflictKeepsTheLocalRow() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    #expect(await sync.syncNow() == .idle)
    await fake.overwriteRow(id: id, version: 2, deleted: true, blob: nil)
    try store.deleteNote(id: id, now: 2)
    await fake.setEditDuringPut { _ in
        try? store.setText(id: id, text: "typed during upload", now: 3)
    }

    // The edit during the upload must break the remembered revision, so the
    // tombstone survives the sync.
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed during upload")
    #expect(note.deleted)
    #expect(note.isDirty)

    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)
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

    #expect(await sync.syncNow() == .failed("A note couldn't be decrypted."))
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

// MARK: store rules

@Test func storeEditorRules() throws {
    let store = try LocalStore(path: tempStoreURL("editor"))
    let id = testID()
    try store.createNote(id: id, text: "first", now: 100)
    var note = try #require(try store.note(id: id))
    #expect(note.isDirty)
    #expect(note.baseVersion == 0 && note.localRevision == 1 && note.syncedRevision == 0)

    try store.setText(id: id, text: "second", now: 200)
    note = try #require(try store.note(id: id))
    #expect(note.text == "second")
    #expect(note.localRevision == 2)
    #expect(note.updatedAt == 200)

    try store.deleteNote(id: id, now: 300)
    #expect(try store.note(id: id) == nil)

    try store.createNote(id: id, text: "again", now: 400)
    try store.pushAccepted(try #require(try store.note(id: id)), version: 1)
    try store.deleteNote(id: id, now: 500)
    let tombstone = try #require(try store.note(id: id))
    #expect(tombstone.deleted)
    #expect(tombstone.isDirty)
    #expect(try store.notes().isEmpty)

    #expect(throws: LocalStoreError.self) {
        try store.setText(id: "missing", text: "x", now: 1)
    }
    #expect(throws: LocalStoreError.self) {
        try store.deleteNote(id: "missing", now: 1)
    }
}

@Test func restoreNoteUndoesBothDeleteShapes() throws {
    let store = try LocalStore(path: tempStoreURL("restore"))
    let uploaded = testID()
    let neverUploaded = testID()

    // A tombstoned note (base_version above 0): restore keeps the captured
    // text and leaves it dirty, so the next push uploads the undelete. The
    // local rev must move past the tombstone's, or a delete push already in
    // flight could land after the restore and erase the undo.
    try store.createNote(id: uploaded, text: "kept", now: 100)
    try store.pushAccepted(try #require(try store.note(id: uploaded)), version: 1)
    let captured = try #require(try store.note(id: uploaded))
    try store.deleteNote(id: uploaded, now: 200)
    try store.restoreNote(captured)
    let restored = try #require(try store.note(id: uploaded))
    #expect(!restored.deleted && restored.text == "kept")
    #expect(restored.updatedAt == 100)
    #expect(restored.baseVersion == 1)
    #expect(restored.isDirty)
    #expect(restored.localRevision > captured.localRevision + 1)

    // A hard-removed note (base_version 0): restore recreates it dirty, and
    // the next push creates it on the server.
    try store.createNote(id: neverUploaded, text: "new", now: 300)
    let capturedNew = try #require(try store.note(id: neverUploaded))
    try store.deleteNote(id: neverUploaded, now: 400)
    #expect(try store.note(id: neverUploaded) == nil)
    try store.restoreNote(capturedNew)
    let recreated = try #require(try store.note(id: neverUploaded))
    #expect(!recreated.deleted && recreated.text == "new" && recreated.baseVersion == 0)
    #expect(recreated.isDirty)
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
    #expect(!restored.deleted)
    #expect(restored.text == "kept")
    #expect(restored.isDirty)

    // The undelete rebases onto nothing (the server row is the tombstone's,
    // deleted) and then goes up as a create.
    #expect(await sync.syncNow() == .idle)
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(!row.deleted)
    #expect(try NotesCrypto.decryptNote(row.blob!, id: id, key: key) == "kept")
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
    let row = await fake.row(id: id)!
    #expect(row.version == 1)
    #expect(try NotesCrypto.decryptNote(row.blob!, id: id, key: key) == "v2 typed offline")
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
    let uploaded = try NotesCrypto.decryptNote(await fake.row(id: id)!.blob!, id: id, key: key)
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
    #expect(try NotesCrypto.decryptNote(row.blob!, id: id, key: key) == "typed offline")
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

@Test func setLockedBlobBumpsLocalRevisionAndStaysDirty() throws {
    let store = try LocalStore(path: tempStoreURL("locked-blob"))
    let id = testID()
    try store.createNote(id: id, text: "first", now: 100)
    let firstBlob = try NotesCrypto.makeLockedNote("first", id: id, password: "lock password 12", iterations: 100).blob
    try store.lockNote(id: id, blob: firstBlob, now: 200)

    let secondBlob = try NotesCrypto.makeLockedNote("second", id: id, password: "lock password 12", iterations: 100).blob
    try store.setLockedBlob(id: id, blob: secondBlob, now: 300)

    let note = try #require(try store.note(id: id))
    #expect(note.isLocked)
    #expect(note.text == nil)
    #expect(note.blob == secondBlob)
    #expect(note.localRevision == 3)  // create, lock, edit
    #expect(note.isDirty)
    #expect(note.updatedAt == 300)

    let plainID = testID()
    try store.createNote(id: plainID, text: "plain", now: 1)
    #expect(throws: LocalStoreError.self) {
        try store.setLockedBlob(id: plainID, blob: secondBlob, now: 2)
    }
}

@Test func reopeningAnOldSchemaStoreAddsTheLockedColumnsAndKeepsTheData() throws {
    let path = tempStoreURL("migration")
    let id = testID()
    // The schema before per-note locking, built by hand so the store's
    // migration path runs.
    var db: OpaquePointer?
    try #require(
        sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK
    )
    defer { sqlite3_close_v2(db) }
    var error: UnsafeMutablePointer<CChar>?
    try #require(
        sqlite3_exec(
            db,
            """
            CREATE TABLE notes (
              id           TEXT PRIMARY KEY,
              text         TEXT NOT NULL,
              deleted      INTEGER NOT NULL,
              base_version INTEGER NOT NULL,
              local_rev    INTEGER NOT NULL,
              synced_rev   INTEGER NOT NULL,
              updated_at   INTEGER NOT NULL
            );
            INSERT INTO notes (id, text, deleted, base_version, local_rev, synced_rev, updated_at)
              VALUES ('\(id)', 'kept text', 0, 1, 1, 1, 12345);
            """,
            nil, nil, &error
        ) == SQLITE_OK)

    let store = try LocalStore(path: path)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "kept text")
    #expect(!note.isLocked)
    #expect(note.blob == nil)
    #expect(note.baseVersion == 1)
    #expect(!note.isDirty)

    // The migrated row keeps working: the old `text NOT NULL` constraint is
    // gone, so the note can lock.
    try store.setText(id: id, text: "edited after migration", now: 2)
    #expect(try store.note(id: id)?.text == "edited after migration")
    let (blob, _) = try NotesCrypto.makeLockedNote(
        "locked after migration", id: id, password: "lock password 12", iterations: 100
    )
    try store.lockNote(id: id, blob: blob, now: 3)
    #expect(try store.note(id: id)?.isLocked == true)
}
