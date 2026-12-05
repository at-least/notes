// Unit tests: they assert the store's own bookkeeping (base_version,
// revision, dirty, the pull cursor), the sync's decision tables, the errors
// the entry points throw, and the store-file migration — internals that stay
// private to the NotesSync target by design (Package.swift). The
// app-visible behaviors have their own package: NotesSyncAcceptanceTests.
import CryptoKit
import Foundation
import NotesSyncTestSupport
import SQLite3
import Testing

@testable import NotesAPI
@testable import NotesCrypto
@testable import NotesSync

@Test func editDuringUploadStaysDirty() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    await fake.setEditDuringPut { _ in
        _ = try? store.setText(id: id, text: "typed during upload", now: 2)
    }

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed during upload")
    #expect(note.isDirty)
    #expect(note.base == 0)

    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .idle)
    let notes = try store.notes()
    let edited = try #require(notes.first { $0.id == id }, "the edited note left the list: \(notes)")
    #expect(edited.text == "typed during upload")
    #expect(edited.isDirty)
    let texts = notes.compactMap(\.text)
    #expect(
        texts.contains { $0.hasPrefix("Conflicted copy of “typed during upload”, ") && $0.contains("original") },
        "no conflict copy of the uploaded text among \(texts)")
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
        _ = try? store.setText(id: id, text: "typed during the push", now: 3)
    }

    // The edit lands while the push conflicts: the note keeps its own base,
    // so the raced edit is not silently adopted onto the server version.
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed during the push")
    #expect(note.base == 1)
    #expect(note.isDirty)

    await fake.setEditDuringPut(nil)
    // The rebase leaves the note and the conflict copy dirty; each sync
    // pushes one more step, so retry until the store is clean.
    for _ in 0..<4 where try store.notes().contains(where: \.isDirty) {
        _ = await sync.syncNow()
    }
    #expect(try store.notes().filter(\.isDirty).map(\.id) == [])
    let uploaded = try NotesCrypto.decryptNote(try #require(await fake.row(id: id)?.blob), id: id, key: key)
    #expect(uploaded == "typed during the push")
    let copies = try store.notes().filter { $0.id != id }
    #expect(!copies.isEmpty)
    #expect(copies.map(\.text).filter { $0?.contains("server text") != true } == [])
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
    #expect(original.base == 2)
    #expect(original.isDirty)
    let copy = try #require(try store.notes().first { $0.id != id })
    let copyText = try #require(copy.text)
    #expect(copyText.hasPrefix("Conflicted copy of “local text”, "), "the copy's text: \(copyText)")
    #expect(copyText.hasSuffix("\n\nserver text"), "the copy's text: \(copyText)")
    // The store's ids are lowercase UUIDs, the copy's included.
    #expect(copy.id == copy.id.lowercased())
    #expect(copy.base == 0)
    #expect(copy.isDirty)
    #expect(copy.updatedAt == currentUpdatedAt)

    // The conflict copy must not loop: both notes go up on the next sync.
    #expect(await sync.syncNow() == .idle)
    let uploadedOriginal = try NotesCrypto.decryptNote(try #require(await fake.row(id: id)?.blob), id: id, key: key)
    #expect(uploadedOriginal == "local text")
    let copyID = copy.id
    let uploadedCopy = try NotesCrypto.decryptNote(try #require(await fake.row(id: copyID)?.blob), id: copyID, key: key)
    #expect(uploadedCopy == copyText)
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
    #expect(note.base == 2)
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
    #expect(!note.deleted)
    #expect(!note.isDirty)
    #expect(note.base == 2)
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
    #expect(note.base == 2)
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
    let cursorAfterFirst = try firstStore.pullPoint().resume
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
    #expect(try reopened.notes().compactMap(\.text).sorted() == ["late", "note 0", "note 1", "note 2"])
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
    #expect(try #require(try store.note(id: newerID)).base == 2)

    let oldBlob = try NotesCrypto.encryptNote("old text", id: newerID, key: key)
    await fake.replaceEpoch("epoch-2", rows: [(newerID, 1, false, oldBlob)])

    #expect(await sync.syncNow() == .idle)
    let kept = try #require(try store.note(id: newerID))
    #expect(kept.text == "v2 text")
    #expect(kept.isDirty)
    #expect(kept.base == 1)
    let recreated = try #require(try store.note(id: lostID))
    #expect(recreated.isDirty)
    #expect(recreated.base == 0)
    // The walk finished in one page, so nothing is pending: a stuck flag
    // would sweep clean notes again on every later sync.
    #expect(try store.pullPoint().pending == false)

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
            == .failed(SyncMessages.undecryptable(receivedAt: 1_700_000_000_001, locale: .current, calendar: .current)))
    #expect(try store.pullPoint() == PullPoint(resume: 0, epoch: nil, pending: false))
    #expect(await fake.changeCalls() == [0])
}

@Test func lockingAnAlreadyLockedNoteWritesNothing() throws {
    let store = try LocalStore(path: tempStoreURL("double-lock"))
    let id = testID()
    try store.createNote(id: id, text: "secret", now: 100)
    let blob = try NotesCrypto.makeLockedNote("secret", id: id, password: "lock password 12", iterations: 100).blob
    try lockNote(store, id, blob: blob, now: 200)

    // A moved row is an outcome, not an error: the write names the rows it took.
    let (relock, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "lock password 12", iterations: 100)
    #expect(try store.sealPlainNote(id: id, now: 300) { _ in relock } == false)
    #expect(try store.note(id: id)?.blob == blob)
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
    #expect(note.base == 2)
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
    #expect(!restored.deleted)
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
    #expect(note.base == 0)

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
    #expect(note.base == 1)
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
    #expect(note.base == 1)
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
    try lockNote(store, id, blob: blob, now: 2)
    #expect(await sync.syncNow() == .idle)

    // Another device's edit is the next version: the server bumps the
    // version on every accepted write, so a row at the device's own base is
    // only ever its own upload.
    let plainBlob = try NotesCrypto.encryptNote("unlocked elsewhere", id: id, key: key)
    await fake.overwriteRow(id: id, version: 3, deleted: false, blob: plainBlob)
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(!note.isLocked)
    #expect(note.text == "unlocked elsewhere")
    #expect(note.blob == nil)
    #expect(note.base == 3)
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
    try lockNote(store, id, blob: firstBlob, now: 2)
    #expect(await sync.syncNow() == .idle)
    let (secondBlob, _) = try NotesCrypto.makeLockedNote("v2", id: id, password: "lock password 12", iterations: 100)
    try setLockedBlob(store, id, from: firstBlob, blob: secondBlob, now: 3)

    let serverBlob = try NotesCrypto.makeLockedNote(
        "edited elsewhere", id: id, password: "lock password 12", iterations: 100
    ).blob
    await fake.overwriteRow(id: id, version: 3, deleted: false, blob: serverBlob)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.isDirty)
    #expect(note.base == 3)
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
    #expect(note.base == 2)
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
    try lockNote(store, id, blob: firstBlob, now: 2)
    #expect(await sync.syncNow() == .idle)
    let (secondBlob, _) = try NotesCrypto.makeLockedNote("v2", id: id, password: "lock password 12", iterations: 100)
    try setLockedBlob(store, id, from: firstBlob, blob: secondBlob, now: 3)

    // Another device unlocked and edited the note: the server row now holds
    // a format-0x01 blob.
    let plainBlob = try NotesCrypto.encryptNote("unlocked elsewhere", id: id, key: key)
    await fake.overwriteRow(id: id, version: 3, deleted: false, blob: plainBlob)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.isLocked)
    #expect(note.blob == secondBlob)
    #expect(note.isDirty)
    #expect(note.base == 3)
    #expect(try store.notes().count == 1)

    #expect(await sync.syncNow() == .idle)
    #expect(await fake.row(id: id)?.blob == secondBlob)
}

@Test func setTextOnALockedNoteWritesNothingAndSaysSo() throws {
    let store = try LocalStore(path: tempStoreURL("text-on-locked"))
    let id = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    let (blob, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "lock password 12", iterations: 100)
    try lockNote(store, id, blob: blob, now: 2)
    let locked = try #require(try store.note(id: id))

    // A locked note's text goes in through its blob alone: a text write
    // would leave the plaintext on disk and on the wire.
    #expect(try store.setText(id: id, text: "typed in the open", now: 3) == false)
    #expect(try store.note(id: id) == locked)
}

@Test func setTextOnATombstoneWritesNothingAndSaysSo() throws {
    let store = try LocalStore(path: tempStoreURL("text-on-tombstone"))
    let id = testID()
    try store.createNote(id: id, text: "kept", now: 1)
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: id)))
    try store.deleteNote(id: id, now: 2)
    let tombstone = try #require(try store.note(id: id))

    // An editor still open on a note deleted elsewhere in the app types into nothing: the delete stands.
    #expect(try store.setText(id: id, text: "typed after the delete", now: 3) == false)
    #expect(try store.note(id: id) == tombstone)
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
    #expect(try store.pullPoint() == PullPoint(resume: 2, epoch: "epoch-1", pending: false))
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

@Test(arguments: [
    (NotesAPIError.tooLarge, "“older” is too large to sync. Shorten it or split it."),
    (NotesAPIError.badRequest, "“older” couldn't sync. Copy its text into a new note."),
])
func aRefusalNamesTheFirstNoteOfItsKind(refusal: NotesAPIError, message: String) async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)
    let older = testID()
    let newer = testID()
    try store.createNote(id: older, text: "older", now: 1)
    try store.createNote(id: newer, text: "newer", now: 2)
    await fake.setPutError(id: older, error: refusal)
    await fake.setPutError(id: newer, error: refusal)

    // The push goes oldest edit first, and the first refusal of a kind keeps the message.
    #expect(await sync.syncNow() == .failed(message))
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
    #expect(note.base == 0)
}

// MARK: decision tables

private func makeNote(
    id: String = "server-id", text: String? = "local", blob: Data? = nil, deleted: Bool = false,
    base: Int = 2, dirty: Bool = true, revision: Int = 7
) -> Note {
    Note(id: id, text: text, updatedAt: 100, blob: blob, deleted: deleted, base: base, dirty: dirty, revision: revision)
}

private func row(version: Int, content: NoteContent, updatedAt: Int = 55) -> NoteRow {
    NoteRow(id: "server-id", version: version, content: content, updatedAt: updatedAt)
}

private func utc() throws -> TimeZone {
    try #require(TimeZone(identifier: "UTC"))
}

/// Every row of the push answer table with values alone.
///
/// The local note and the answer are built here, the blobs sealed by
/// NotesCrypto under a fresh key. A row whose text no rule reads is sealed so
/// the key cannot open it, which proves the rule never tried.
@Test func thePushWriteTableMapsEveryAnswerToItsWrite() throws {
    let key = NotesCrypto.generateMasterKey()
    let zone = try utc()
    let serverText = try NotesCrypto.encryptNote("server", id: "server-id", key: key)
    let sameText = try NotesCrypto.encryptNote("local", id: "server-id", key: key)
    let unreadable = try NotesCrypto.encryptNote("server", id: "server-id", key: NotesCrypto.generateMasterKey())
    let sealedForAnotherNote = try NotesCrypto.encryptNote("server", id: "another-id", key: key)
    let tombstone = makeNote(text: nil, blob: nil, deleted: true)
    let living = makeNote()
    let lockedBlob = Data([2, 9, 9])
    let locked = makeNote(text: nil, blob: lockedBlob)
    func write(_ note: Note, _ outcome: PutNoteOutcome) throws -> PushWrite {
        try SyncDecisions.pushWrite(local: note, outcome: outcome, key: key, newID: "c", timeZone: zone)
    }

    // Applied: a living note goes clean on its version; a tombstone's row is
    // removed — the delete landed.
    #expect(try write(living, .applied(version: 3)) == .clean(base: 3))
    #expect(try write(tombstone, .applied(version: 3)) == .remove)

    // A no-row conflict — the server lost the note: rebase onto nothing; the
    // next push creates (a living note) or lands the delete at base 0.
    #expect(try write(living, .conflict(current: nil)) == .rebase(base: 0))
    #expect(try write(tombstone, .conflict(current: nil)) == .rebase(base: 0))

    // An older server row — a delete included — is lost newer data: rebase
    // onto the older version, before any shape branch is read.
    #expect(try write(living, .conflict(current: row(version: 1, content: .deleted))) == .rebase(base: 1))
    #expect(try write(locked, .conflict(current: row(version: 1, content: .live(Data([2, 1]))))) == .rebase(base: 1))

    // Both deleted: the row is removed outright.
    #expect(try write(tombstone, .conflict(current: row(version: 2, content: .deleted))) == .remove)

    // The local note against the server's delete: keep the text, rebase; the
    // next push undeletes.
    #expect(try write(living, .conflict(current: row(version: 2, content: .deleted))) == .rebase(base: 2))

    // Locked against locked: the blobs decide. Equal is the earlier upload's
    // accepted answer whose response went missing (lost 200).
    #expect(try write(locked, .conflict(current: row(version: 2, content: .live(lockedBlob)))) == .clean(base: 2))
    #expect(try write(locked, .conflict(current: row(version: 2, content: .live(Data([2, 8]))))) == .rebase(base: 2))

    // Anything against a locked row: nothing the master key can read, so
    // rebase without a copy — a tombstone included.
    #expect(try write(living, .conflict(current: row(version: 2, content: .live(Data([2, 5]))))) == .rebase(base: 2))
    #expect(try write(tombstone, .conflict(current: row(version: 2, content: .live(Data([2, 5]))))) == .rebase(base: 2))

    // A locked note against an ordinary row: no plaintext to compare and no
    // copy — the sealed blob wins, rebased, and the row is never decrypted.
    #expect(try write(locked, .conflict(current: row(version: 2, content: .live(unreadable)))) == .rebase(base: 2))

    // Lost 200 on an ordinary row: the server already holds exactly what was
    // sent.
    #expect(try write(living, .conflict(current: row(version: 2, content: .live(sameText)))) == .clean(base: 2))

    // The local delete lost against an edit: the server text wins, clean.
    #expect(
        try write(tombstone, .conflict(current: row(version: 2, content: .live(serverText))))
            == .resurrect(text: "server", base: 2, updatedAt: 55))

    // Both edited: the local text stays, rebased and dirty; the server text
    // survives in the conflict copy.
    #expect(
        try write(living, .conflict(current: row(version: 2, content: .live(serverText))))
            == .rebaseWithCopy(
                base: 2,
                copy: ConflictCopy(id: "c", text: "Conflicted copy of “local”, 1970-01-01 00:00\n\nserver", updatedAt: 55)))

    // A conflict row the key cannot open — another key, a blob sealed for
    // another note — ends the sync, named by the row's arrival.
    #expect(throws: SyncEnd.undecryptable(55)) {
        try write(living, .conflict(current: row(version: 2, content: .live(unreadable))))
    }
    #expect(throws: SyncEnd.undecryptable(55)) {
        try write(living, .conflict(current: row(version: 2, content: .live(sealedForAnotherNote))))
    }
}

/// Every row of the pull table with values alone, the blobs sealed by
/// NotesCrypto under a fresh key.
@Test func thePullPageTableMapsEveryRowToItsWrite() throws {
    let key = NotesCrypto.generateMasterKey()
    let serverText = try NotesCrypto.encryptNote("server", id: "server-id", key: key)
    let unreadable = try NotesCrypto.encryptNote("server", id: "server-id", key: NotesCrypto.generateMasterKey())
    let sealedForAnotherNote = try NotesCrypto.encryptNote("server", id: "another-id", key: key)
    func local(dirty: Bool, base: Int, revision: Int = 7) -> [String: Note] {
        let note = makeNote(base: base, dirty: dirty, revision: revision)
        return [note.id: note]
    }
    func plan(_ local: [String: Note], _ rows: [NoteRow]) throws -> [RowWrite] {
        try SyncDecisions.pullWrites(local: local, rows: rows, key: key)
    }
    let deleted = row(version: 3, content: .deleted)
    let living = row(version: 3, content: .live(serverText))

    // No local row: a tombstone is nothing; content inserts, clean on the
    // row's version at its edit time.
    #expect(try plan([:], [deleted]) == [])
    #expect(
        try plan([:], [living])
            == [.insert(id: "server-id", text: "server", blob: nil, base: 3, updatedAt: 55)])

    // A dirty note is never touched by a pull — its push resolves it.
    #expect(try plan(local(dirty: true, base: 1), [deleted]) == [])
    #expect(try plan(local(dirty: true, base: 1), [living]) == [])

    // An older row — a delete included — lost newer data: keep the local
    // content, dirty on the older base, under the revision read.
    #expect(
        try plan(local(dirty: false, base: 2), [row(version: 1, content: .deleted)])
            == [.rebase(id: "server-id", revision: 7, base: 1)])
    #expect(
        try plan(local(dirty: false, base: 2), [row(version: 1, content: .live(serverText))])
            == [.rebase(id: "server-id", revision: 7, base: 1)])

    // Past the base: the row wins — remove, or replace with the row's content.
    #expect(try plan(local(dirty: false, base: 2), [deleted]) == [.remove(id: "server-id", revision: 7)])
    #expect(
        try plan(local(dirty: false, base: 2), [living])
            == [.replace(id: "server-id", revision: 7, text: "server", blob: nil, base: 3, updatedAt: 55)])

    // The blob rule: a 0x02 row is the locked blob verbatim, whatever the
    // rest of its bytes.
    #expect(
        try plan([:], [row(version: 3, content: .live(Data([2, 5])))])
            == [.insert(id: "server-id", text: nil, blob: Data([2, 5]), base: 3, updatedAt: 55)])

    // The device's own upload come back: a clean note already on the row's
    // version is left alone, before the blob rule runs — the row's blob here
    // is one the key cannot open. Only a living row at
    // its own version is that upload: a delete at the same version removes.
    #expect(try plan(local(dirty: false, base: 3), [living]) == [])
    #expect(try plan(local(dirty: false, base: 3), [row(version: 3, content: .live(unreadable))]) == [])
    #expect(try plan(local(dirty: false, base: 3), [deleted]) == [.remove(id: "server-id", revision: 7)])

    // A blob the key cannot open ends the sync, named by the row's arrival:
    // another key, a blob sealed for another note.
    for bad in [unreadable, sealedForAnotherNote] {
        #expect(throws: SyncEnd.undecryptable(55)) {
            try plan([:], [row(version: 3, content: .live(bad))])
        }
    }

    // Two rows for one id in a page: the later is decided against what the
    // earlier leaves — the insert's revision 0, or the remove's absence.
    #expect(
        try plan(
            [:],
            [
                row(version: 3, content: .live(serverText)),
                row(version: 4, content: .live(serverText)),
            ])
            == [
                .insert(id: "server-id", text: "server", blob: nil, base: 3, updatedAt: 55),
                .replace(id: "server-id", revision: 0, text: "server", blob: nil, base: 4, updatedAt: 55),
            ])
    #expect(
        try plan(
            local(dirty: false, base: 2),
            [
                row(version: 3, content: .deleted),
                row(version: 4, content: .live(serverText)),
            ])
            == [
                .remove(id: "server-id", revision: 7),
                .insert(id: "server-id", text: "server", blob: nil, base: 4, updatedAt: 55),
            ])

    // A rebased note is dirty from then on in the page, with its own content:
    // the later row, past its new base, is left to the push.
    let lockedLocal = makeNote(text: nil, blob: Data([2, 7]), base: 2, dirty: false)
    #expect(
        try plan(
            [lockedLocal.id: lockedLocal],
            [
                row(version: 1, content: .live(serverText)),
                row(version: 4, content: .live(serverText)),
            ])
            == [.rebase(id: "server-id", revision: 7, base: 1)])
}

/// What a push sends for each shape of note, with values alone.
@Test func aPushSendsADeleteALockedBlobVerbatimOrTheTextUnderTheKey() throws {
    let key = NotesCrypto.generateMasterKey()
    #expect(try SyncDecisions.wireContent(of: makeNote(text: nil, blob: nil, deleted: true), key: key) == .deleted)

    // The stored blob as it is: nothing is sealed again under the master key.
    let lockedBlob = Data([2, 9, 9])
    #expect(try SyncDecisions.wireContent(of: makeNote(text: nil, blob: lockedBlob), key: key) == .live(lockedBlob))

    let plain = makeNote()
    let content = try SyncDecisions.wireContent(of: plain, key: key)
    guard case .live(let sent) = content else {
        Issue.record("a plain note's push sent \(content), not a blob")
        return
    }
    #expect(sent != Data(try #require(plain.text).utf8))
    #expect(try NotesCrypto.decryptNote(sent, id: plain.id, key: key) == plain.text)

    // A living row with neither text nor blob is one the file's CHECK refuses: met anyway, it ends the sync as a
    // could-not-sync, and nothing is sent for it.
    #expect(throws: SyncEnd.cantSync) {
        try SyncDecisions.wireContent(of: makeNote(text: nil, blob: nil), key: key)
    }
}

/// The master-key reader's two failures: the Keychain item it could not read
/// keeps its own end, and anything else is retried.
@Test func aKeyReadFailureEndsTheSyncByWhatTheReaderThrew() {
    struct OtherFailure: Error {}
    #expect(SyncEnd.of(keyReadFailure: KeychainReadFailure.keychainUnreadable) == .keychainUnreadable)
    #expect(SyncEnd.of(keyReadFailure: OtherFailure()) == .cantSync)
    #expect(SyncEnd.of(keyReadFailure: NotesAPIError.network) == .cantSync)
}

/// Every row of the walk table with values alone.
@Test func theWalkTableMapsEveryPageToItsBookkeeping() {
    // `next` is past every `since` the rows ask from unless a row sets it.
    func page(epoch: String, ids: [String] = ["a"], next: Int = 9, more: Bool) -> ChangesResponse {
        ChangesResponse(
            epoch: epoch,
            notes: ids.map { NoteRow(id: $0, version: 1, content: .live(Data()), updatedAt: 1) },
            next: next, more: more)
    }
    let fresh = PullPoint(resume: 0, epoch: nil, pending: false)
    let afterFirstPage = PullPoint(resume: 1, epoch: "e1", pending: true)
    let settled = PullPoint(resume: 5, epoch: "e1", pending: false)

    // The epoch differs and the walk had left 0: drop the page, ask from 0 —
    // mid-walk or not.
    #expect(SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e2", more: false)) == .refetchFromZero)
    #expect(SyncDecisions.walkPlan(point: afterFirstPage, since: 1, page: page(epoch: "e3", more: false)) == .refetchFromZero)

    // The epoch differs at 0 — a first sync, or the page from 0 after a flip:
    // the walk starts here, and ends too when the page is the last.
    #expect(SyncDecisions.walkPlan(point: fresh, since: 0, page: page(epoch: "e1", more: true)) == .apply(.started(ids: ["a"])))
    #expect(
        SyncDecisions.walkPlan(point: settled, since: 0, page: page(epoch: "e2", more: false))
            == .apply(.startedAndEnded(ids: ["a"])))

    // A page that says more and stands where it was asked from is stalled,
    // whatever the walk: at 0, mid-walk and on an ordinary page. A page
    // dropped for its epoch is not judged, and a last page ends the pull.
    #expect(SyncDecisions.walkPlan(point: fresh, since: 0, page: page(epoch: "e1", next: 0, more: true)) == .stalled)
    #expect(SyncDecisions.walkPlan(point: afterFirstPage, since: 1, page: page(epoch: "e1", next: 1, more: true)) == .stalled)
    #expect(SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e1", next: 5, more: true)) == .stalled)
    #expect(
        SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e2", next: 5, more: true)) == .refetchFromZero)
    #expect(SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e1", next: 5, more: false)) == .apply(.none))

    // The same epoch: a pending walk continues and ends on the page that says
    // no more; with no walk pending, an ordinary page.
    #expect(
        SyncDecisions.walkPlan(point: afterFirstPage, since: 1, page: page(epoch: "e1", more: true))
            == .apply(.continued(ids: ["a"])))
    #expect(
        SyncDecisions.walkPlan(point: afterFirstPage, since: 1, page: page(epoch: "e1", more: false))
            == .apply(.ended(ids: ["a"])))
    #expect(SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e1", more: false)) == .apply(.none))
}

/// Every row of the status table with values alone (spec 6).
@Test func theStatusTableMapsEveryEndToItsStatus() throws {
    let locale = Locale(identifier: "en_US")
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try utc()
    func status(_ end: SyncEnd?, _ refusals: Refusals = Refusals()) -> SyncStatus {
        SyncStatus(end: end, refusals: refusals, locale: locale, calendar: calendar)
    }
    let tooLarge = Refusals(tooLarge: "Big", rejected: nil)
    let both = Refusals(tooLarge: "Big", rejected: "Bad")

    #expect(status(nil) == .idle)
    #expect(status(.offline) == .idle)
    #expect(status(.needsUnlock) == .needsUnlock)
    // The two stops that keep the Keychain item say so and need the user:
    // they are failures, not self-healing retries.
    let keychainSentence = "Notes can't read its key in the Keychain. Unlock the device and try again."
    let keyringSentence =
        "The server's password record is damaged. "
        + "Notes can't sync, lock, unlock or change a password until it is repaired."
    #expect(status(.keychainUnreadable) == .failed(keychainSentence))
    #expect(status(.keyringUnusable) == .failed(keyringSentence))
    #expect(status(.serverProblem) == .retrying("Notes couldn't sync. The server had a problem. It will try again."))
    #expect(status(.cantSync) == .retrying("Notes couldn't sync. It will try again."))

    // The too-large message tells the user a way out, so it wins over the
    // rejected one.
    #expect(status(nil, both) == .failed("“Big” is too large to sync. Shorten it or split it."))
    #expect(status(nil, Refusals(rejected: "Bad")) == .failed("“Bad” couldn't sync. Copy its text into a new note."))

    // A refusal outranks offline: the silence of idle is for being offline,
    // not for a note that will not sync until the user acts. Any other early end still says what ended it.
    #expect(status(.offline, tooLarge) == .failed("“Big” is too large to sync. Shorten it or split it."))
    #expect(status(.offline, Refusals(rejected: "Bad")) == .failed("“Bad” couldn't sync. Copy its text into a new note."))
    #expect(status(.keychainUnreadable, tooLarge) == .failed(keychainSentence))
    #expect(status(.serverProblem, tooLarge) == .retrying("Notes couldn't sync. The server had a problem. It will try again."))
    #expect(status(.cantSync, tooLarge) == .retrying("Notes couldn't sync. It will try again."))

    // An undecryptable row outranks a refusal: it stops every later sync.
    var style = Date.RelativeFormatStyle(presentation: .named)
    style.locale = locale
    style.calendar = calendar
    let expected =
        "A note received " + Date(timeIntervalSince1970: 0.055).formatted(style)
        + " couldn't be decrypted. Notes stopped syncing."
    #expect(status(.undecryptable(55), tooLarge) == .failed(expected))
    #expect(status(.undecryptable(55)) == .failed(expected))

    // The one mapping for every server failure the push does not handle per
    // note: a 400 or a 413 here is a could-not-sync, the contract produces
    // neither.
    #expect(SyncEnd.of(.network) == .offline)
    #expect(SyncEnd.of(.serverError(500)) == .serverProblem)
    #expect(SyncEnd.of(.badResponse) == .serverProblem)
    #expect(SyncEnd.of(.badRequest) == .cantSync)
    #expect(SyncEnd.of(.tooLarge) == .cantSync)
}

/// Three causes, three ends: only another key's id asks for the unlock
/// (which deletes the Keychain item); a blob that does not parse stops with
/// its own message and keeps the item.
@Test func theKeyringCheckEndsTheSyncForAnotherKey() throws {
    let key = NotesCrypto.generateMasterKey()
    #expect(SyncDecisions.keyringCheck(blob: try makeKeyringData(key: key), key: key) == nil)
    #expect(SyncDecisions.keyringCheck(blob: try makeKeyringData(key: NotesCrypto.generateMasterKey()), key: key) == .needsUnlock)
}

@Test func theKeyringCheckStopsOnABlobThatDoesNotParse() throws {
    let key = NotesCrypto.generateMasterKey()
    // Not JSON; and a keyring of another format, which the key-id read refuses too.
    #expect(SyncDecisions.keyringCheck(blob: Data([1, 2, 3]), key: key) == .keyringUnusable)
    var otherFormat = try #require(
        JSONSerialization.jsonObject(with: makeKeyringData(key: key)) as? [String: Any], "the keyring fixture is a JSON object")
    otherFormat["format"] = 2
    #expect(
        SyncDecisions.keyringCheck(blob: try JSONSerialization.data(withJSONObject: otherFormat), key: key) == .keyringUnusable)
}

@Test func theConflictCopyDateIsTheServerEditTimeToTheMinuteInTheZoneGiven() throws {
    // 1_700_000_000_000 ms is 2023-11-14 22:13 UTC; the copy pins it to the
    // minute so the same edit reads the same on every device.
    #expect(
        SyncDecisions.conflictCopyText(
            localTitle: "Trip", serverEditedAt: 1_700_000_000_000, serverText: "server text", timeZone: try utc())
            == "Conflicted copy of “Trip”, 2023-11-14 22:13\n\nserver text")
    // The zone is an argument, not the process's: the same instant reads
    // 2023-11-15 07:13 in Tokyo.
    let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
    #expect(
        SyncDecisions.conflictCopyText(
            localTitle: "Trip", serverEditedAt: 1_700_000_000_000, serverText: "server text", timeZone: tokyo)
            == "Conflicted copy of “Trip”, 2023-11-15 07:13\n\nserver text")
}

@Test func theSyncMessagesAreByteExact() throws {
    let keyringSentence =
        "The server's password record is damaged. "
        + "Notes can't sync, lock, unlock or change a password until it is repaired."
    #expect(SyncMessages.couldNotSync == "Notes couldn't sync. It will try again.")
    #expect(SyncMessages.keychainUnreadable == "Notes can't read its key in the Keychain. Unlock the device and try again.")
    #expect(SyncMessages.keyringUnusable == keyringSentence)
    #expect(SyncMessages.serverProblem == "Notes couldn't sync. The server had a problem. It will try again.")
    // The decrypt failure names the row by its arrival in the device's
    // relative style, with the locale and calendar given.
    let locale = Locale(identifier: "en_US")
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try utc()
    var style = Date.RelativeFormatStyle(presentation: .named)
    style.locale = locale
    style.calendar = calendar
    let expected =
        "A note received " + Date(timeIntervalSince1970: 0).formatted(style)
        + " couldn't be decrypted. Notes stopped syncing."
    #expect(SyncMessages.undecryptable(receivedAt: 0, locale: locale, calendar: calendar) == expected)
    #expect(SyncMessages.undecryptable(receivedAt: 0, locale: Locale(identifier: "fr_FR"), calendar: calendar) != expected)
    #expect(SyncMessages.tooLarge("Trip") == "“Trip” is too large to sync. Shorten it or split it.")
    #expect(SyncMessages.rejected("Trip") == "“Trip” couldn't sync. Copy its text into a new note.")
}

@Test func aNoteTitlesItselfFromItsFirstNonEmptyLine() {
    func title(_ text: String?) -> String {
        Note(id: "n", text: text, updatedAt: 0, blob: nil, deleted: false, base: 0, dirty: true, revision: 0).title
    }
    #expect(title("first\nsecond") == "first")
    #expect(title("\n \nsecond") == "second")
    // Every newline ends a line, a CRLF included.
    #expect(title("first\r\nsecond") == "first")
    #expect(title("  spaced  \nsecond") == "spaced")
    #expect(title("") == "New Note")
    #expect(title("\n \n") == "New Note")
    // A locked note has no text: sync's messages still name it.
    #expect(title(nil) == "New Note")
}

// MARK: guarded writes

@Test func aGuardedWriteWithAStaleRevisionWritesNothing() throws {
    let store = try LocalStore(path: tempStoreURL("cas"))
    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    let read = try #require(try store.note(id: id))
    try store.setText(id: id, text: "v2", now: 2)

    // The edit landed between the read and the write: every write is dropped,
    // silently, and the note's own push resolves it.
    try store.writePushAnswer(.clean(base: 4), for: read)
    try store.writePushAnswer(.rebase(base: 4), for: read)
    try store.writePushAnswer(.resurrect(text: "server", base: 4, updatedAt: 9), for: read)
    try store.writePushAnswer(.remove, for: read)
    try store.writePushAnswer(
        .rebaseWithCopy(base: 4, copy: ConflictCopy(id: "copy", text: "server", updatedAt: 9)), for: read)
    let after = try #require(try store.note(id: id))
    #expect(after.text == "v2")
    #expect(after.base == 0)
    #expect(after.isDirty)
    // The dropped copy plan wrote no orphan row: the plan was one
    // transaction.
    #expect(try store.note(id: "copy") == nil)

    // With the fresh read the write applies.
    try store.writePushAnswer(.clean(base: 4), for: after)
    let caught = try #require(try store.note(id: id))
    #expect(caught.base == 4)
    #expect(!caught.isDirty)
}

/// A push answer the guard refuses still stands a tombstone on the version
/// the server applied: the delete descends from the content just uploaded,
/// and on the old base its next push would meet that upload as another
/// device's edit.
@Test func aRefusedAnswerStandsATombstoneOnTheUploadedVersion() throws {
    let store = try LocalStore(path: tempStoreURL("cas-tombstone"))
    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: id)))
    try store.setText(id: id, text: "v2", now: 2)
    let read = try #require(try store.note(id: id))
    try store.deleteNote(id: id, now: 3)

    try store.writePushAnswer(.clean(base: 2), for: read)
    let tombstone = try #require(try store.note(id: id))
    #expect(tombstone.deleted)
    #expect(tombstone.base == 2)
    #expect(tombstone.isDirty)

    // A living row that moved is left alone: its next push resolves it.
    try store.restoreNote(read)
    try store.writePushAnswer(.clean(base: 2), for: read)
    #expect(try store.note(id: id)?.base == 1)
}

@Test func syncWritesDoNotBumpTheRevisionEditorWritesDo() throws {
    let store = try LocalStore(path: tempStoreURL("revisions"))
    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(try store.note(id: id)?.revision == 0)
    try store.setText(id: id, text: "v2", now: 2)
    let edited = try #require(try store.note(id: id))
    #expect(edited.revision == 1)

    // The pull's write keeps the revision, so the engine's read stays valid
    // across it.
    try store.writePullPage(
        writes: [.replace(id: id, revision: 1, text: "server", blob: nil, base: 5, updatedAt: 3)],
        resume: 1, epoch: "epoch", resync: .none)
    let pulled = try #require(try store.note(id: id))
    #expect(pulled.text == "server")
    #expect(pulled.base == 5)
    #expect(pulled.revision == 1)
    try store.writePushAnswer(.clean(base: 5), for: pulled)
    #expect(try store.note(id: id)?.revision == 1)

    // A write against a stale revision is skipped without an error.
    try store.writePullPage(
        writes: [.replace(id: id, revision: 99, text: "loser", blob: nil, base: 6, updatedAt: 4)],
        resume: 2, epoch: "epoch", resync: .none)
    #expect(try store.note(id: id)?.text == "server")

    // Every editor write on an existing row bumps by one: lock, delete,
    // restore.
    let (blob, _) = try NotesCrypto.makeLockedNote("sealed", id: id, password: "lock password 12", iterations: 100)
    try lockNote(store, id, blob: blob, now: 4)
    #expect(try store.note(id: id)?.revision == 2)
    let locked = try #require(try store.note(id: id))
    try store.deleteNote(id: id, now: 5)
    let tombstone = try #require(try store.note(id: id))
    #expect(tombstone.revision == 3)
    try store.restoreNote(locked)
    #expect(try store.note(id: id)?.revision == 4)
}

/// The pull's rebase and remove are guarded as its replace is: an edit that landed between the page's read and
/// its write keeps the row, its base and its text, for the note's own push to resolve.
@Test func aPullWriteWithAStaleRevisionWritesNothing() throws {
    let store = try LocalStore(path: tempStoreURL("pull-cas"))
    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    try store.writePushAnswer(.clean(base: 3), for: try #require(try store.note(id: id)))
    let read = try #require(try store.note(id: id))
    try store.setText(id: id, text: "typed during the pull", now: 2)
    let edited = try #require(try store.note(id: id))

    try store.writePullPage(
        writes: [.rebase(id: id, revision: read.revision, base: 1)], resume: 1, epoch: "epoch", resync: .none)
    #expect(try store.note(id: id) == edited)
    try store.writePullPage(
        writes: [.remove(id: id, revision: read.revision)], resume: 2, epoch: "epoch", resync: .none)
    #expect(try store.note(id: id) == edited)

    // Under the revision the row holds, each lands.
    try store.writePullPage(
        writes: [.rebase(id: id, revision: edited.revision, base: 1)], resume: 3, epoch: "epoch", resync: .none)
    #expect(try store.note(id: id)?.base == 1)
    try store.writePullPage(
        writes: [.remove(id: id, revision: edited.revision)], resume: 4, epoch: "epoch", resync: .none)
    #expect(try store.note(id: id) == nil)
}

/// The app's session gives up on a request that sends nothing for the
/// figure PLAN's Assumptions table holds; the session is the one NotesApp's
/// client runs on.
@Test func theAppsOwnSessionGivesUpAfterTwentyIdleSeconds() {
    #expect(URLSessionNotesAPI.appSession.configuration.timeoutIntervalForRequest == 20)
}

/// Every answer the app reads is the server's own: the app's session keeps
/// no response cache and no cookies.
@Test func theAppsOwnSessionKeepsNoCacheAndNoCookies() {
    let configuration = URLSessionNotesAPI.appSession.configuration
    #expect(configuration.urlCache == nil)
    #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    #expect(configuration.httpCookieStorage == nil)
    #expect(!configuration.httpShouldSetCookies)
}

/// A discarded empty note keeps deleteNote's two shapes: the row goes, or
/// the tombstone is dirty with its revision moved past any push in flight.
@Test func aDiscardedEmptyNoteTakesEitherDeleteShape() throws {
    let store = try LocalStore(path: tempStoreURL("discard"))
    let neverUploaded = testID()
    try store.createNote(id: neverUploaded, text: "", now: 1)
    #expect(try store.discardEmptyNote(id: neverUploaded, now: 2))
    #expect(try store.note(id: neverUploaded) == nil)

    let uploaded = testID()
    try store.createNote(id: uploaded, text: "", now: 1)
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: uploaded)))
    #expect(try store.discardEmptyNote(id: uploaded, now: 3))
    let tombstone = try #require(try store.note(id: uploaded))
    #expect(tombstone.deleted)
    #expect(tombstone.text == nil)
    #expect(tombstone.blob == nil)
    #expect(tombstone.isDirty)
    #expect(tombstone.revision == 1)
    #expect(tombstone.updatedAt == 3)
    #expect(try store.notes().isEmpty)
}

@Test func theEditorRulesHoldForEveryWrite() throws {
    let store = try LocalStore(path: tempStoreURL("editor-rules"))
    let id = testID()

    // Create: dirty on no base.
    try store.createNote(id: id, text: "first", now: 1)
    let created = try #require(try store.note(id: id))
    #expect(created.base == 0)
    #expect(created.isDirty)
    try store.setText(id: id, text: "second", now: 2)
    #expect(try store.note(id: id)?.text == "second")
    #expect(try store.note(id: id)?.updatedAt == 2)

    // Lock: the plaintext leaves, the blob stays, the base does not move —
    // the server has never seen the locked blob.
    let (blob, _) = try NotesCrypto.makeLockedNote("second", id: id, password: "lock password 12", iterations: 100)
    try lockNote(store, id, blob: blob, now: 3)
    let lockedNote = try #require(try store.note(id: id))
    #expect(lockedNote.isLocked)
    #expect(lockedNote.text == nil)
    #expect(lockedNote.blob == blob)
    #expect(lockedNote.isDirty)
    #expect(lockedNote.base == 0)

    // Rewrap: the blob swaps, still dirty.
    let (rewrapped, _) = try NotesCrypto.makeLockedNote("rewrapped", id: id, password: "lock password 12", iterations: 100)
    try setLockedBlob(store, id, from: blob, blob: rewrapped, now: 4)
    let rewrappedNote = try #require(try store.note(id: id))
    #expect(rewrappedNote.blob == rewrapped)
    #expect(rewrappedNote.isDirty)
    #expect(rewrappedNote.updatedAt == 4)
    // An editor write: a push answer read before it must not land after it.
    #expect(rewrappedNote.revision == lockedNote.revision + 1)

    // A never-uploaded note deletes outright: no tombstone remains.
    let fresh = testID()
    try store.createNote(id: fresh, text: "gone", now: 5)
    try store.deleteNote(id: fresh, now: 6)
    #expect(try store.note(id: fresh) == nil)

    // An uploaded note becomes a content-less tombstone, absent from the
    // list.
    let uploaded = testID()
    try store.createNote(id: uploaded, text: "kept", now: 7)
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: uploaded)))
    try store.deleteNote(id: uploaded, now: 8)
    let tombstone = try #require(try store.note(id: uploaded))
    #expect(tombstone.deleted)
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
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: a)))
    // The undo captures the note as it stands when the delete lands: synced
    // at v1, like the list state the app's undo restores.
    let capturedA = try #require(try store.note(id: a))
    try store.deleteNote(id: a, now: 2)
    try store.restoreNote(capturedA)
    let restored = try #require(try store.note(id: a))
    #expect(!restored.deleted)
    #expect(restored.text == "kept")
    #expect(restored.isDirty)
    #expect(restored.base == 1)

    // Shape two: the delete push already removed the row; the undo recreates
    // it from the captured note, dirty on the captured base.
    let b = testID()
    try store.createNote(id: b, text: "gone", now: 3)
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: b)))
    let capturedB = try #require(try store.note(id: b))
    try store.deleteNote(id: b, now: 4)
    let bTombstone = try #require(try store.note(id: b))
    try store.writePushAnswer(.remove, for: bTombstone)
    #expect(try store.note(id: b) == nil)
    try store.restoreNote(capturedB)
    let recreated = try #require(try store.note(id: b))
    #expect(recreated.text == "gone")
    #expect(recreated.isDirty)
    #expect(recreated.base == 1)
}

@Test func restoringATombstoneCaptureIsRefusedByTheFile() throws {
    let store = try LocalStore(path: tempStoreURL("restore-tombstone"))
    let id = testID()
    try store.createNote(id: id, text: "kept", now: 1)
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: id)))
    try store.deleteNote(id: id, now: 2)
    let tombstone = try #require(try store.note(id: id))

    // The restore is one upsert; the inserted row is checked before its
    // conflict path runs, so a capture with neither text nor blob (a
    // tombstone captured by mistake) cannot come back as a living note.
    let refusal = try #require(throws: LocalStoreError.self) {
        try store.restoreNote(tombstone)
    }
    #expect("\(refusal)".contains("CHECK constraint failed"), "the restore threw \(refusal)")
    let after = try #require(try store.note(id: id))
    #expect(after.deleted)
    #expect(after.revision == tombstone.revision)
}

@Test func aPageIsOneTransactionARowWriteFailsAndNothingOfItLands() throws {
    let store = try LocalStore(path: tempStoreURL("page-transaction"))
    let other = testID()
    let colliding = testID()
    try store.createNote(id: colliding, text: "typed", now: 1)

    // The page inserts a row, then one under an id the editor created
    // meanwhile (a collision on the wire): the second insert fails the
    // UNIQUE constraint, and the rollback takes the first row, the point,
    // the epoch and the walk's flag with it. The editor's note is untouched.
    #expect(throws: LocalStoreError.self) {
        try store.writePullPage(
            writes: [
                .insert(id: other, text: "server", blob: nil, base: 1, updatedAt: 2),
                .insert(id: colliding, text: "server", blob: nil, base: 1, updatedAt: 2),
            ],
            resume: 9, epoch: "epoch-1", resync: .started(ids: [other]))
    }
    #expect(try store.note(id: other) == nil)
    #expect(try store.note(id: colliding)?.text == "typed")
    #expect(try store.pullPoint() == PullPoint(resume: 0, epoch: nil, pending: false))
}

@Test func aPageReadsItsRowsInOneQueryWithTheirRevisions() throws {
    let store = try LocalStore(path: tempStoreURL("page-rows"))
    let plain = testID()
    let edited = testID()
    try store.createNote(id: plain, text: "plain", now: 1)
    try store.createNote(id: edited, text: "edited", now: 2)
    try store.setText(id: edited, text: "v2", now: 3)

    let found = try store.notes(ids: [plain, edited, "missing", plain])
    #expect(Set(found.keys) == [plain, edited])
    #expect(found[plain]?.revision == 0)
    #expect(found[edited]?.revision == 1)
    #expect(try store.notes(ids: []).isEmpty)
}

@Test func theSweepMarksExactlyTheCleanUploadedNotesTheWalkNeverReturned() throws {
    let store = try LocalStore(path: tempStoreURL("sweep"))
    func uploaded(_ text: String) throws -> String {
        let id = testID()
        try store.createNote(id: id, text: text, now: 1)
        try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: id)))
        return id
    }
    let lost = try uploaded("lost")
    let returned = try uploaded("returned")
    let stillDirty = try uploaded("edited offline")
    try store.setText(id: stillDirty, text: "typed", now: 2)
    let tombstone = try uploaded("deleted offline")
    try store.deleteNote(id: tombstone, now: 2)
    let neverUploaded = testID()
    try store.createNote(id: neverUploaded, text: "new", now: 3)

    try store.writePullPage(writes: [], resume: 4, epoch: "epoch-2", resync: .ended(ids: [returned]))

    // Lost in the restore: back to no base and dirty, for the next push to
    // re-create. Returned, dirty, deleted and never-uploaded notes are left
    // alone — each for a condition of the one statement.
    let lostNote = try #require(try store.note(id: lost))
    #expect(lostNote.base == 0)
    #expect(lostNote.isDirty)
    #expect(lostNote.text == "lost")
    #expect(try store.note(id: returned)?.base == 1)
    #expect(try store.note(id: returned)?.isDirty == false)
    let dirtyNote = try #require(try store.note(id: stillDirty))
    #expect(dirtyNote.base == 1)
    #expect(dirtyNote.text == "typed")
    let deletedNote = try #require(try store.note(id: tombstone))
    #expect(deletedNote.deleted)
    #expect(deletedNote.base == 1)
    let fresh = try #require(try store.note(id: neverUploaded))
    #expect(fresh.base == 0)
    #expect(fresh.text == "new")
    #expect(try store.pullPoint() == PullPoint(resume: 4, epoch: "epoch-2", pending: false))
}

/// A walk interrupted mid-way keeps its flag and its list in the file; a
/// second flip whose walk is one page starts the list afresh before it
/// sweeps, so an id the old walk returned does not spare a note the new one
/// lost.
@Test func aOnePageWalkAfterAnInterruptedOneSweepsAgainstItsOwnIds() throws {
    let store = try LocalStore(path: tempStoreURL("walk-restart"))
    let lost = testID()
    try store.createNote(id: lost, text: "lost", now: 1)
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: lost)))

    // The first walk returns the note on its first page, then the sync dies.
    try store.writePullPage(writes: [], resume: 1, epoch: "epoch-1", resync: .started(ids: [lost]))
    #expect(try store.pullPoint() == PullPoint(resume: 1, epoch: "epoch-1", pending: true))

    // The server flips again and the new walk is one page without the note.
    try store.writePullPage(writes: [], resume: 1, epoch: "epoch-2", resync: .startedAndEnded(ids: []))
    let note = try #require(try store.note(id: lost))
    #expect(note.base == 0)
    #expect(note.isDirty)
    #expect(try store.pullPoint() == PullPoint(resume: 1, epoch: "epoch-2", pending: false))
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
            INSERT INTO notes VALUES ('d', 'tombstone text', 1, 4, 5, 5, 400);
            """)
    let store = try LocalStore(path: url)

    let clean = try #require(try store.note(id: "a"))
    #expect(clean.text == "clean")
    #expect(clean.base == 3)
    #expect(!clean.isDirty)
    let dirty = try #require(try store.note(id: "b"))
    #expect(dirty.text == "edited offline")
    #expect(dirty.isDirty)
    // The tombstone's content is dropped; its delete state is kept.
    let tombstone = try #require(try store.note(id: "c"))
    #expect(tombstone.deleted)
    #expect(tombstone.text == nil)
    #expect(tombstone.isDirty)
    // The old arithmetic called this one clean; a tombstone is always dirty.
    let cleanByTheOldRule = try #require(try store.note(id: "d"))
    #expect(cleanByTheOldRule.deleted)
    #expect(cleanByTheOldRule.isDirty)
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
    #expect(carried.base == 2)
    // The old arithmetic (local_rev 3 over synced_rev 2) marks it dirty.
    #expect(carried.isDirty)

    // The constraint that blocked locking is gone: the note stays plain, and
    // a living note can be locked at last.
    try store.createNote(id: "n", text: "plain", now: 2)
    let (blob, _) = try NotesCrypto.makeLockedNote("plain", id: "n", password: "lock password 12", iterations: 100)
    try lockNote(store, "n", blob: blob, now: 3)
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
    #expect(tombstone.deleted)
    #expect(tombstone.text == nil)
    #expect(tombstone.isDirty)
    // The resume point survives the rename; no resync is pending.
    #expect(try store.pullPoint() == PullPoint(resume: 42, epoch: "epoch-9", pending: false))
    #expect(try fileUserVersion(url) == 1)
}

/// A file stamped by a later build may lay its tables out differently: this build refuses to open it and writes
/// nothing, so the stamp stands for the build that can read it.
@Test func aFileStampedByALaterBuildIsRefused() throws {
    let url = try writeLegacyStore(name: "later-build", sql: "PRAGMA user_version = 2;")
    let refusal = try #require(throws: LocalStoreError.self) {
        _ = try LocalStore(path: url)
    }
    #expect("\(refusal)".contains("version 2 is newer"), "the open threw \(refusal)")
    #expect(try fileUserVersion(url) == 2)
}
