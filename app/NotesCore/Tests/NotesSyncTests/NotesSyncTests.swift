import CryptoKit
import Foundation
import NotesSyncTestSupport
import SQLite3
import Testing

@testable import NotesAPI
@testable import NotesCrypto
@testable import NotesSync

@Test func anEditMadeDuringItsOwnUploadGoesUpNextWithNoConflictCopy() async throws {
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
    #expect(note.base == 1)

    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .idle)
    let notes = try store.notes()
    #expect(notes.map(\.id) == [id], "the store holds \(notes)")
    let edited = try #require(notes.first)
    #expect(edited.text == "typed during upload")
    #expect(!edited.isDirty)
    #expect(edited.base == 2)
    let row = try #require(await fake.row(id: id))
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "typed during upload")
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

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed during the push")
    #expect(note.base == 1)
    #expect(note.isDirty)

    await fake.setEditDuringPut(nil)
    // The rebase leaves the note and its conflict copy dirty, and each sync pushes one step.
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
    #expect(copy.id == copy.id.lowercased())
    #expect(copy.base == 0)
    #expect(copy.isDirty)
    #expect(copy.updatedAt == currentUpdatedAt)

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

@Test func theResumePointSurvivesReopeningTheStore() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(1)
    let path = tempStoreURL("resume-point")

    let firstStore = try LocalStore(path: path)
    let firstSync = Sync(
        store: firstStore, api: fake, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent, masterKey: { key })
    for index in 0..<3 {
        let id = testID()
        await fake.overwriteRow(
            id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("note \(index)", id: id, key: key))
    }
    #expect(await firstSync.syncNow() == .idle)
    let resumeAfterFirst = try firstStore.pullPoint().resume
    #expect(resumeAfterFirst > 0)

    let reopened = try LocalStore(path: path)
    let lateID = testID()
    await fake.overwriteRow(
        id: lateID, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("late", id: lateID, key: key))
    let lateSync = Sync(
        store: reopened, api: fake, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent, masterKey: { key })
    #expect(await lateSync.syncNow() == .idle)
    // A full page reports more=true, hence the extra last call.
    let calls = await fake.changeCalls()
    #expect(calls.first == 0)
    #expect(calls.count == 6)
    #expect(calls[3] == Int(resumeAfterFirst))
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
    #expect(try store.pullPoint().pending == false)

    #expect(await sync.syncNow() == .idle)
    let uploaded = try NotesCrypto.decryptNote(try #require(await fake.row(id: newerID)?.blob), id: newerID, key: key)
    #expect(uploaded == "v2 text")
    let row = await fake.row(id: lostID)
    #expect(try NotesCrypto.decryptNote(try #require(row?.blob), id: lostID, key: key) == "lost note")
}

@Test func undecryptableBlobEndsSyncWithoutMovingTheResumePoint() async throws {
    let key = NotesCrypto.generateMasterKey()
    let otherKey = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let locale = Locale(identifier: "en_US")
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try utc()
    let store = try LocalStore(path: tempStoreURL("unit"))
    let sync = Sync(store: store, api: fake, locale: locale, calendar: calendar, masterKey: { key })

    let id = testID()
    await fake.overwriteRow(
        id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("opaque", id: id, key: otherKey))

    let firstTick = FakeNotesAPI.clockStart + 1
    #expect(
        await sync.syncNow()
            == .failed(SyncMessages.undecryptable(receivedAt: firstTick, locale: locale, calendar: calendar)))
    #expect(try store.pullPoint() == PullPoint(resume: 0, epoch: nil, pending: false))
    #expect(await fake.changeCalls() == [0])
}

@Test func lockingAnAlreadyLockedNoteWritesNothing() throws {
    let store = try LocalStore(path: tempStoreURL("double-lock"))
    let id = testID()
    try store.createNote(id: id, text: "secret", now: 100)
    let blob = try NotesCrypto.makeLockedNote("secret", id: id, password: "lock password 12", iterations: 100).blob
    try lockNote(store, id, blob: blob, now: 200)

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
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)

    try store.restoreNote(captured)
    let restored = try #require(try store.note(id: id))
    #expect(!restored.deleted)
    #expect(restored.text == "kept")
    #expect(restored.isDirty)

    #expect(await sync.syncNow() == .idle)
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(!row.deleted)
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "kept")
}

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

    #expect(try store.setText(id: id, text: "typed over the lock", now: 3) == false)
    #expect(try store.note(id: id) == locked)
}

@Test func setTextOnATombstoneWritesNothingAndSaysSo() throws {
    let store = try LocalStore(path: tempStoreURL("text-on-tombstone"))
    let id = testID()
    try store.createNote(id: id, text: "kept", now: 1)
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: id)))
    try store.deleteNote(id: id, now: 2)
    let tombstone = try #require(try store.note(id: id))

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

    #expect(
        await sync.syncNow()
            == .retrying("Notes couldn't sync. The server had a problem. It will try again."))
    let note = try #require(try store.note(id: id))
    #expect(note.isDirty)
    #expect(note.base == 0)
}

private func makeNote(
    id: String = "server-id", text: String? = "local", blob: Data? = nil, deleted: Bool = false,
    base: Int = 2, dirty: Bool = true, revision: Int = 7
) -> Note {
    Note(id: id, text: text, updatedAt: 100, blob: blob, deleted: deleted, base: base, isDirty: dirty, revision: revision)
}

private func row(version: Int, content: NoteContent, updatedAt: Int = 55) -> NoteRow {
    NoteRow(id: "server-id", version: version, content: content, updatedAt: updatedAt)
}

private func utc() throws -> TimeZone {
    try #require(TimeZone(identifier: "UTC"))
}

/// A row whose text no rule reads is sealed so the key cannot open it: the rule never tried.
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

    #expect(try write(living, .applied(version: 3)) == .clean(base: 3))
    #expect(try write(tombstone, .applied(version: 3)) == .remove)

    #expect(try write(living, .conflict(current: nil)) == .rebase(base: 0))
    #expect(try write(tombstone, .conflict(current: nil)) == .rebase(base: 0))

    #expect(try write(living, .conflict(current: row(version: 1, content: .deleted))) == .rebase(base: 1))
    #expect(try write(locked, .conflict(current: row(version: 1, content: .live(Data([2, 1]))))) == .rebase(base: 1))

    #expect(try write(tombstone, .conflict(current: row(version: 2, content: .deleted))) == .remove)

    #expect(try write(living, .conflict(current: row(version: 2, content: .deleted))) == .rebase(base: 2))

    #expect(try write(locked, .conflict(current: row(version: 2, content: .live(lockedBlob)))) == .clean(base: 2))
    #expect(try write(locked, .conflict(current: row(version: 2, content: .live(Data([2, 8]))))) == .rebase(base: 2))

    #expect(try write(living, .conflict(current: row(version: 2, content: .live(Data([2, 5]))))) == .rebase(base: 2))
    #expect(try write(tombstone, .conflict(current: row(version: 2, content: .live(Data([2, 5]))))) == .rebase(base: 2))

    #expect(try write(locked, .conflict(current: row(version: 2, content: .live(unreadable)))) == .rebase(base: 2))

    #expect(try write(living, .conflict(current: row(version: 2, content: .live(sameText)))) == .clean(base: 2))

    #expect(
        try write(tombstone, .conflict(current: row(version: 2, content: .live(serverText))))
            == .resurrect(text: "server", base: 2, updatedAt: 55))

    #expect(
        try write(living, .conflict(current: row(version: 2, content: .live(serverText))))
            == .rebaseWithCopy(
                base: 2,
                copy: ConflictCopy(id: "c", text: "Conflicted copy of “local”, 1970-01-01 00:00\n\nserver", updatedAt: 55)))

    #expect(throws: SyncEnd.undecryptable(55)) {
        try write(living, .conflict(current: row(version: 2, content: .live(unreadable))))
    }
    #expect(throws: SyncEnd.undecryptable(55)) {
        try write(living, .conflict(current: row(version: 2, content: .live(sealedForAnotherNote))))
    }
}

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

    #expect(try plan([:], [deleted]) == [])
    #expect(
        try plan([:], [living])
            == [.insert(id: "server-id", content: .text("server"), base: 3, updatedAt: 55)])

    #expect(try plan(local(dirty: true, base: 1), [deleted]) == [])
    #expect(try plan(local(dirty: true, base: 1), [living]) == [])

    #expect(
        try plan(local(dirty: false, base: 2), [row(version: 1, content: .deleted)])
            == [.rebase(id: "server-id", revision: 7, base: 1)])
    #expect(
        try plan(local(dirty: false, base: 2), [row(version: 1, content: .live(serverText))])
            == [.rebase(id: "server-id", revision: 7, base: 1)])

    #expect(try plan(local(dirty: false, base: 2), [deleted]) == [.remove(id: "server-id", revision: 7)])
    #expect(
        try plan(local(dirty: false, base: 2), [living])
            == [.replace(id: "server-id", revision: 7, content: .text("server"), base: 3, updatedAt: 55)])

    #expect(
        try plan([:], [row(version: 3, content: .live(Data([2, 5])))])
            == [.insert(id: "server-id", content: .lockedBlob(Data([2, 5])), base: 3, updatedAt: 55)])

    // The unreadable blob holds the own-upload rule ahead of the blob rule.
    #expect(try plan(local(dirty: false, base: 3), [living]) == [])
    #expect(try plan(local(dirty: false, base: 3), [row(version: 3, content: .live(unreadable))]) == [])
    #expect(try plan(local(dirty: false, base: 3), [deleted]) == [.remove(id: "server-id", revision: 7)])

    for bad in [unreadable, sealedForAnotherNote] {
        #expect(throws: SyncEnd.undecryptable(55)) {
            try plan([:], [row(version: 3, content: .live(bad))])
        }
    }

    #expect(
        try plan(
            [:],
            [
                row(version: 3, content: .live(serverText)),
                row(version: 4, content: .live(serverText)),
            ])
            == [
                .insert(id: "server-id", content: .text("server"), base: 3, updatedAt: 55),
                .replace(id: "server-id", revision: 0, content: .text("server"), base: 4, updatedAt: 55),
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
                .insert(id: "server-id", content: .text("server"), base: 4, updatedAt: 55),
            ])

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

@Test func aPushSendsADeleteALockedBlobVerbatimOrTheTextUnderTheKey() throws {
    let key = NotesCrypto.generateMasterKey()
    #expect(try SyncDecisions.wireContent(of: makeNote(text: nil, blob: nil, deleted: true), key: key) == .deleted)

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

    #expect(throws: SyncEnd.cantSync) {
        try SyncDecisions.wireContent(of: makeNote(text: nil, blob: nil), key: key)
    }
}

@Test func aRefusalKeepsTheFirstTitleOfItsKindAndLeavesTheOtherKindAlone() {
    let both = Refusals(tooLargeTitle: "Big", rejectedTitle: "Bad")

    #expect(Refusals().refusing(.tooLarge, title: "Big") == Refusals(tooLargeTitle: "Big", rejectedTitle: nil))
    #expect(Refusals().refusing(.badRequest, title: "Bad") == Refusals(tooLargeTitle: nil, rejectedTitle: "Bad"))
    #expect(both.refusing(.tooLarge, title: "Later") == both)
    #expect(both.refusing(.badRequest, title: "Later") == both)
    #expect(Refusals(rejectedTitle: "Bad").refusing(.tooLarge, title: "Big") == both)
}

@Test(arguments: [NotesAPIError.network, .serverError(500), .badResponse])
func anErrorThatIsNoNotesOwnRefusalEndsTheSync(error: NotesAPIError) {
    let both = Refusals(tooLargeTitle: "Big", rejectedTitle: "Bad")

    #expect(both.refusing(error, title: "Third") == nil)
}

@Test func aKeyReadFailureEndsTheSyncByWhatTheReaderThrew() {
    struct OtherFailure: Error {}
    #expect(SyncEnd.of(keyReadFailure: KeychainReadFailure.keychainUnreadable) == .keychainUnreadable)
    #expect(SyncEnd.of(keyReadFailure: OtherFailure()) == .cantSync)
    #expect(SyncEnd.of(keyReadFailure: NotesAPIError.network) == .cantSync)
}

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

    #expect(SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e2", more: false)) == .refetchFromZero)
    #expect(SyncDecisions.walkPlan(point: afterFirstPage, since: 1, page: page(epoch: "e3", more: false)) == .refetchFromZero)

    #expect(SyncDecisions.walkPlan(point: fresh, since: 0, page: page(epoch: "e1", more: true)) == .apply(.started(ids: ["a"])))
    #expect(
        SyncDecisions.walkPlan(point: settled, since: 0, page: page(epoch: "e2", more: false))
            == .apply(.startedAndEnded(ids: ["a"])))

    #expect(SyncDecisions.walkPlan(point: fresh, since: 0, page: page(epoch: "e1", next: 0, more: true)) == .stalled)
    #expect(SyncDecisions.walkPlan(point: afterFirstPage, since: 1, page: page(epoch: "e1", next: 1, more: true)) == .stalled)
    #expect(SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e1", next: 5, more: true)) == .stalled)
    #expect(
        SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e2", next: 5, more: true)) == .refetchFromZero)
    #expect(SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e1", next: 5, more: false)) == .apply(.none))

    #expect(
        SyncDecisions.walkPlan(point: afterFirstPage, since: 1, page: page(epoch: "e1", more: true))
            == .apply(.continued(ids: ["a"])))
    #expect(
        SyncDecisions.walkPlan(point: afterFirstPage, since: 1, page: page(epoch: "e1", more: false))
            == .apply(.ended(ids: ["a"])))
    #expect(SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e1", more: false)) == .apply(.none))
}

@Test func theStatusTableMapsEveryEndToItsStatus() throws {
    let locale = Locale(identifier: "en_US")
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try utc()
    func status(_ end: SyncEnd?, _ refusals: Refusals = Refusals()) -> SyncStatus {
        SyncStatus(end: end, refusals: refusals, locale: locale, calendar: calendar)
    }
    let tooLarge = Refusals(tooLargeTitle: "Big", rejectedTitle: nil)
    let both = Refusals(tooLargeTitle: "Big", rejectedTitle: "Bad")

    #expect(status(nil) == .idle)
    #expect(status(.offline) == .idle)
    #expect(status(.needsUnlock) == .needsUnlock)
    let keychainSentence = "Notes can't read its key in the Keychain. Unlock the device and try again."
    let keyringSentence =
        "The server's password record is damaged. "
        + "Notes can't sync, lock, unlock or change a password until it is repaired."
    #expect(status(.keychainUnreadable) == .failed(keychainSentence))
    #expect(status(.keyringUnusable) == .failed(keyringSentence))
    #expect(status(.serverProblem) == .retrying("Notes couldn't sync. The server had a problem. It will try again."))
    #expect(status(.cantSync) == .retrying("Notes couldn't sync. It will try again."))

    #expect(status(nil, both) == .failed("“Big” is too large to sync. Shorten it or split it."))
    #expect(status(nil, Refusals(rejectedTitle: "Bad")) == .failed("“Bad” couldn't sync. Copy its text into a new note."))

    #expect(status(.offline, tooLarge) == .failed("“Big” is too large to sync. Shorten it or split it."))
    #expect(status(.offline, Refusals(rejectedTitle: "Bad")) == .failed("“Bad” couldn't sync. Copy its text into a new note."))
    #expect(status(.keychainUnreadable, tooLarge) == .failed(keychainSentence))
    #expect(status(.serverProblem, tooLarge) == .retrying("Notes couldn't sync. The server had a problem. It will try again."))
    #expect(status(.cantSync, tooLarge) == .retrying("Notes couldn't sync. It will try again."))

    var style = Date.RelativeFormatStyle(presentation: .named)
    style.locale = locale
    style.calendar = calendar
    let expected =
        "A note received " + Date(timeIntervalSince1970: 0.055).formatted(style)
        + " couldn't be decrypted. Notes stopped syncing."
    #expect(status(.undecryptable(55), tooLarge) == .failed(expected))
    #expect(status(.undecryptable(55)) == .failed(expected))

    #expect(SyncEnd.of(.network) == .offline)
    #expect(SyncEnd.of(.serverError(500)) == .serverProblem)
    #expect(SyncEnd.of(.badResponse) == .serverProblem)
    #expect(SyncEnd.of(.badRequest) == .cantSync)
    #expect(SyncEnd.of(.tooLarge) == .cantSync)
}

@Test func theKeyringCheckEndsTheSyncForAnotherKey() throws {
    let key = NotesCrypto.generateMasterKey()
    #expect(SyncDecisions.keyringCheck(blob: try makeKeyringData(key: key), key: key) == nil)
    #expect(SyncDecisions.keyringCheck(blob: try makeKeyringData(key: NotesCrypto.generateMasterKey()), key: key) == .needsUnlock)
}

@Test func theKeyringCheckStopsOnABlobThatDoesNotParse() throws {
    let key = NotesCrypto.generateMasterKey()
    #expect(SyncDecisions.keyringCheck(blob: Data([1, 2, 3]), key: key) == .keyringUnusable)
    var otherFormat = try #require(
        JSONSerialization.jsonObject(with: makeKeyringData(key: key)) as? [String: Any], "the keyring fixture is a JSON object")
    otherFormat["format"] = 2
    #expect(
        SyncDecisions.keyringCheck(blob: try JSONSerialization.data(withJSONObject: otherFormat), key: key) == .keyringUnusable)
}

@Test func theConflictCopyDateIsTheServerEditTimeToTheMinuteInTheZoneGiven() throws {
    #expect(
        SyncDecisions.conflictCopyText(
            localTitle: "Trip", serverEditedAt: 1_700_000_000_000, serverText: "server text", timeZone: try utc())
            == "Conflicted copy of “Trip”, 2023-11-14 22:13\n\nserver text")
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
        Note(id: "n", text: text, updatedAt: 0, blob: nil, deleted: false, base: 0, isDirty: true, revision: 0).title
    }
    #expect(title("first\nsecond") == "first")
    #expect(title("\n \nsecond") == "second")
    #expect(title("first\r\nsecond") == "first")
    #expect(title("  spaced  \nsecond") == "spaced")
    #expect(title("") == "New Note")
    #expect(title("\n \n") == "New Note")
    #expect(title(nil) == "New Note")
}

@Test func aGuardedWriteWithAStaleRevisionWritesNothing() throws {
    let store = try LocalStore(path: tempStoreURL("cas"))
    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    let read = try #require(try store.note(id: id))
    try store.setText(id: id, text: "v2", now: 2)

    try store.writePushAnswer(.clean(base: 3), for: read)
    try store.writePushAnswer(.rebase(base: 4), for: read)
    try store.writePushAnswer(.resurrect(text: "server", base: 4, updatedAt: 9), for: read)
    try store.writePushAnswer(.remove, for: read)
    try store.writePushAnswer(
        .rebaseWithCopy(base: 4, copy: ConflictCopy(id: "copy", text: "server", updatedAt: 9)), for: read)
    let after = try #require(try store.note(id: id))
    #expect(after.text == "v2")
    #expect(after.base == 3)
    #expect(after.isDirty)
    #expect(try store.note(id: "copy") == nil)

    try store.writePushAnswer(.clean(base: 4), for: after)
    let caught = try #require(try store.note(id: id))
    #expect(caught.base == 4)
    #expect(!caught.isDirty)
}

@Test func aRefusedAnswerStandsARowStillOnTheSentBaseOnTheUploadedVersion() throws {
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

    try store.restoreNote(read)
    try store.writePushAnswer(.clean(base: 3), for: read)
    let restored = try #require(try store.note(id: id))
    #expect(restored.text == "v2")
    #expect(restored.base == 3)
    #expect(restored.isDirty)

    try store.writePushAnswer(.clean(base: 9), for: read)
    #expect(try store.note(id: id)?.base == 3)
}

@Test func syncWritesDoNotBumpTheRevisionEditorWritesDo() throws {
    let store = try LocalStore(path: tempStoreURL("revisions"))
    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(try store.note(id: id)?.revision == 0)
    try store.setText(id: id, text: "v2", now: 2)
    let edited = try #require(try store.note(id: id))
    #expect(edited.revision == 1)

    try store.writePullPage(
        writes: [.replace(id: id, revision: 1, content: .text("server"), base: 5, updatedAt: 3)],
        resume: 1, epoch: "epoch", resync: .none)
    let pulled = try #require(try store.note(id: id))
    #expect(pulled.text == "server")
    #expect(pulled.base == 5)
    #expect(pulled.revision == 1)
    try store.writePushAnswer(.clean(base: 5), for: pulled)
    #expect(try store.note(id: id)?.revision == 1)

    try store.writePullPage(
        writes: [.replace(id: id, revision: 99, content: .text("loser"), base: 6, updatedAt: 4)],
        resume: 2, epoch: "epoch", resync: .none)
    #expect(try store.note(id: id)?.text == "server")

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

    try store.writePullPage(
        writes: [.rebase(id: id, revision: edited.revision, base: 1)], resume: 3, epoch: "epoch", resync: .none)
    #expect(try store.note(id: id)?.base == 1)
    try store.writePullPage(
        writes: [.remove(id: id, revision: edited.revision)], resume: 4, epoch: "epoch", resync: .none)
    #expect(try store.note(id: id) == nil)
}

@Test func theAppsOwnSessionGivesUpAfterTwentyIdleSeconds() {
    #expect(URLSessionNotesAPI.appSession.configuration.timeoutIntervalForRequest == 20)
}

@Test func theAppsOwnSessionKeepsNoCacheAndNoCookies() {
    let configuration = URLSessionNotesAPI.appSession.configuration
    #expect(configuration.urlCache == nil)
    #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    #expect(configuration.httpCookieStorage == nil)
    #expect(!configuration.httpShouldSetCookies)
}

@Test func theAppsOwnSessionStoresNoCredentials() {
    #expect(URLSessionNotesAPI.appSession.configuration.urlCredentialStorage == nil)
}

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

    try store.createNote(id: id, text: "first", now: 1)
    let created = try #require(try store.note(id: id))
    #expect(created.base == 0)
    #expect(created.isDirty)
    try store.setText(id: id, text: "second", now: 2)
    #expect(try store.note(id: id)?.text == "second")
    #expect(try store.note(id: id)?.updatedAt == 2)

    let (blob, _) = try NotesCrypto.makeLockedNote("second", id: id, password: "lock password 12", iterations: 100)
    try lockNote(store, id, blob: blob, now: 3)
    let lockedNote = try #require(try store.note(id: id))
    #expect(lockedNote.isLocked)
    #expect(lockedNote.text == nil)
    #expect(lockedNote.blob == blob)
    #expect(lockedNote.isDirty)
    #expect(lockedNote.base == 0)

    let (rewrapped, _) = try NotesCrypto.makeLockedNote("rewrapped", id: id, password: "lock password 12", iterations: 100)
    try setLockedBlob(store, id, from: blob, blob: rewrapped, now: 4)
    let rewrappedNote = try #require(try store.note(id: id))
    #expect(rewrappedNote.blob == rewrapped)
    #expect(rewrappedNote.isDirty)
    #expect(rewrappedNote.updatedAt == 4)
    #expect(rewrappedNote.revision == lockedNote.revision + 1)

    let fresh = testID()
    try store.createNote(id: fresh, text: "gone", now: 5)
    try store.deleteNote(id: fresh, now: 6)
    #expect(try store.note(id: fresh) == nil)

    let uploaded = testID()
    try store.createNote(id: uploaded, text: "kept", now: 7)
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: uploaded)))
    try store.deleteNote(id: uploaded, now: 8)
    let tombstone = try #require(try store.note(id: uploaded))
    #expect(tombstone.deleted)
    #expect(tombstone.text == nil)
    #expect(tombstone.isDirty)
    #expect(try store.notes().map(\.id) == [id])

    #expect(throws: LocalStoreError.self) {
        try store.setText(id: "missing", text: "x", now: 1)
    }
    #expect(throws: LocalStoreError.self) {
        try store.deleteNote(id: "missing", now: 1)
    }
}

@Test func restoringBothDeleteShapesWritesTheNoteBackDirty() throws {
    let store = try LocalStore(path: tempStoreURL("restore-shapes"))

    let a = testID()
    try store.createNote(id: a, text: "kept", now: 1)
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: a)))
    let capturedA = try #require(try store.note(id: a))
    try store.deleteNote(id: a, now: 2)
    try store.restoreNote(capturedA)
    let restored = try #require(try store.note(id: a))
    #expect(!restored.deleted)
    #expect(restored.text == "kept")
    #expect(restored.isDirty)
    #expect(restored.base == 1)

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

    #expect(throws: LocalStoreError.self) {
        try store.writePullPage(
            writes: [
                .insert(id: other, content: .text("server"), base: 1, updatedAt: 2),
                .insert(id: colliding, content: .text("server"), base: 1, updatedAt: 2),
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

@Test func aOnePageWalkAfterAnInterruptedOneSweepsAgainstItsOwnIds() throws {
    let store = try LocalStore(path: tempStoreURL("walk-restart"))
    let lost = testID()
    try store.createNote(id: lost, text: "lost", now: 1)
    try store.writePushAnswer(.clean(base: 1), for: try #require(try store.note(id: lost)))

    try store.writePullPage(writes: [], resume: 1, epoch: "epoch-1", resync: .started(ids: [lost]))
    #expect(try store.pullPoint() == PullPoint(resume: 1, epoch: "epoch-1", pending: true))

    try store.writePullPage(writes: [], resume: 1, epoch: "epoch-2", resync: .startedAndEnded(ids: []))
    let note = try #require(try store.note(id: lost))
    #expect(note.base == 0)
    #expect(note.isDirty)
    #expect(try store.pullPoint() == PullPoint(resume: 1, epoch: "epoch-2", pending: false))
}

@Test func theSchemaRefusesRowsThatBreakTheLockingInvariant() throws {
    let path = tempStoreURL("check")
    _ = try LocalStore(path: path)
    var db: OpaquePointer?
    guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let opened = db else {
        throw LocalStoreError.sqlite("cannot reopen \(path.path) for the raw writes")
    }
    defer { sqlite3_close_v2(opened) }

    #expect(
        sqlite3_exec(
            opened,
            "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES ('ok', 'text', NULL, 1, 0, 0, 1, 1)",
            nil, nil, nil) == SQLITE_OK)
    let refused = [
        "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES ('x', 'text', X'02', 1, 0, 0, 1, 1)",
        "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES ('y', NULL, NULL, 1, 0, 0, 1, 1)",
        "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES ('z', 'text', NULL, 1, 0, 1, 1, 1)",
    ]
    for sql in refused {
        #expect(sqlite3_exec(opened, sql, nil, nil, nil) != SQLITE_OK, "accepted: \(sql)")
    }
}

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
    let tombstone = try #require(try store.note(id: "c"))
    #expect(tombstone.deleted)
    #expect(tombstone.text == nil)
    #expect(tombstone.isDirty)
    let cleanByTheOldRule = try #require(try store.note(id: "d"))
    #expect(cleanByTheOldRule.deleted)
    #expect(cleanByTheOldRule.isDirty)
    #expect(try store.notes().count == 2)
    #expect(try fileUserVersion(url) == 1)
}

@Test func aFileAnInterruptedOpenLeftAlteredCarriesItsNotes() throws {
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
    #expect(carried.isDirty)

    try store.createNote(id: "n", text: "plain", now: 2)
    let (blob, _) = try NotesCrypto.makeLockedNote("plain", id: "n", password: "lock password 12", iterations: 100)
    try lockNote(store, "n", blob: blob, now: 3)
    #expect(try store.note(id: "n")?.isLocked == true)
}

@Test func theCurrentShapeFileCarriesAcrossWithItsCursorRenamed() throws {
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
    #expect(try store.pullPoint() == PullPoint(resume: 42, epoch: "epoch-9", pending: false))
    #expect(try fileUserVersion(url) == 1)
}

@Test func aFileStampedByALaterBuildIsRefused() throws {
    let url = try writeLegacyStore(name: "later-build", sql: "PRAGMA user_version = 2;")
    let refusal = try #require(throws: LocalStoreError.self) {
        _ = try LocalStore(path: url)
    }
    #expect("\(refusal)".contains("version 2 is newer"), "the open threw \(refusal)")
    #expect(try fileUserVersion(url) == 2)
}
