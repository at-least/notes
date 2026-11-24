import CryptoKit
import Foundation
import NotesCrypto
import Testing
@testable import NotesSync

// Stage 4: store and sync, against a fake NotesAPI that applies the server
// contract (PLAN.md) in memory.

func testID() -> String {
    UUID().uuidString.lowercased()
}

func tempStoreURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("notescore-\(name)-\(UUID().uuidString).sqlite3")
}

func makeKeyringData(key: SymmetricKey) throws -> Data {
    try NotesCrypto.makeKeyring(
        masterKey: key, password: "test password 12",
        recoveryCode: NotesCrypto.makeRecoveryCode(), iterations: 100
    )
}

func makeClient(fake: FakeNotesAPI, key: SymmetricKey) throws -> (store: LocalStore, sync: Sync) {
    let store = try LocalStore(path: tempStoreURL("unit"))
    let sync = Sync(store: store, api: fake, masterKey: { key })
    return (store, sync)
}

@Test func offlineEditsQueueAndUploadInOneSync() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    await fake.setNetworkDown(true)
    let first = testID()
    let second = testID()
    try store.createNote(id: first, text: "first", now: 1)
    try store.createNote(id: second, text: "second", now: 2)

    #expect(await sync.syncNow() == .offline)
    #expect(try store.notes().allSatisfy(\.isDirty))
    #expect(await fake.putCalls().isEmpty)

    await fake.setNetworkDown(false)
    #expect(await sync.syncNow() == .synced)
    #expect(Set(await fake.putCalls()) == [first, second])
    #expect(try store.notes().allSatisfy { !$0.isDirty })
    for (id, text) in [(first, "first"), (second, "second")] {
        let row = await fake.row(id: id)
        let uploaded = try NotesCrypto.decryptNote(row!.blob!, id: id, key: key)
        #expect(uploaded == text)
    }
}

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

    #expect(await sync.syncNow() == .waiting(1))
    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed during upload")
    #expect(note.isDirty)
    #expect(note.baseVersion == 0)

    // The next sync resolves it: the server text (the accepted "original")
    // becomes a conflict copy, the typed text goes up.
    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .waiting(2))
    let notes = try store.notes()
    #expect(notes.contains { $0.id == id && $0.text == "typed during upload" && $0.isDirty })
    #expect(notes.contains { $0.text.hasPrefix("Conflict copy, ") && $0.text.contains("original") })
}

@Test func pullArrivingWhileUserTypesDoesNotOverwrite() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .synced)
    let blob = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: blob)

    await fake.setEditDuringChanges {
        try? store.setText(id: id, text: "typed during pull", now: 2)
    }
    #expect(await sync.syncNow() == .waiting(1))
    await fake.setEditDuringChanges(nil)

    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed during pull")
    #expect(note.isDirty)
}

@Test func pullSkipsDirtyNotes() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .synced)
    try store.setText(id: id, text: "typed offline", now: 2)
    let blob = try NotesCrypto.encryptNote("pulled text", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: blob)

    // Push runs first and resolves the conflict (the local text stays, a
    // conflict copy holds the server text), so at pull time the note is
    // still dirty and the row must not overwrite it.
    #expect(await sync.syncNow() == .waiting(2))
    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed offline")
    #expect(note.isDirty)
}

@Test func conflictEditedEditedKeepsLocalTextAndAddsCopy() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    #expect(await sync.syncNow() == .synced)
    let blob = try NotesCrypto.encryptNote("server text", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: blob)
    let currentUpdatedAt = await fake.row(id: id)!.updatedAt
    try store.setText(id: id, text: "local text", now: 2)

    #expect(await sync.syncNow() == .waiting(2))
    let original = try #require(try store.note(id: id))
    #expect(original.text == "local text")
    #expect(original.baseVersion == 2)
    #expect(original.isDirty)
    let copy = try #require(try store.notes().first { $0.id != id })
    #expect(copy.text.hasPrefix("Conflict copy, "))
    #expect(copy.text.hasSuffix("\n\nserver text"))
    #expect(copy.baseVersion == 0)
    #expect(copy.isDirty)
    #expect(copy.updatedAt == currentUpdatedAt)

    // The table never loops: both notes go up on the next sync.
    #expect(await sync.syncNow() == .synced)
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
    #expect(await sync.syncNow() == .synced)
    await fake.overwriteRow(id: id, version: 2, deleted: true, blob: nil)
    try store.setText(id: id, text: "local text", now: 2)

    #expect(await sync.syncNow() == .waiting(1))
    let note = try #require(try store.note(id: id))
    #expect(note.text == "local text")
    #expect(note.baseVersion == 2)
    #expect(note.isDirty)

    // The next push undeletes it.
    #expect(await sync.syncNow() == .synced)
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
    #expect(await sync.syncNow() == .synced)
    let blob = try NotesCrypto.encryptNote("server text v2", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: blob)
    let currentUpdatedAt = await fake.row(id: id)!.updatedAt
    try store.deleteNote(id: id, now: 2)

    #expect(await sync.syncNow() == .synced)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "server text v2")
    #expect(!note.deleted)
    #expect(!note.isDirty)
    #expect(note.baseVersion == 2)
    #expect(note.updatedAt == currentUpdatedAt)
    // A clean note pushes nothing: the server row is untouched.
    #expect(Set(await fake.putCalls()) == [id])
}

@Test func conflictDeletedDeletedRemovesLocalRow() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    #expect(await sync.syncNow() == .synced)
    await fake.overwriteRow(id: id, version: 2, deleted: true, blob: nil)
    try store.deleteNote(id: id, now: 2)

    #expect(await sync.syncNow() == .synced)
    #expect(try store.note(id: id) == nil)
}

@Test func lost200MakesNoConflictCopy() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "text v1", now: 1)
    #expect(await sync.syncNow() == .synced)
    try store.setText(id: id, text: "text v2", now: 2)

    // The server accepts the write, then the response is lost.
    await fake.setLoseResponseAfterApply(true)
    #expect(await sync.syncNow() == .offline)
    await fake.setLoseResponseAfterApply(false)

    // The retry detects the lost 200: no conflict copy.
    #expect(await sync.syncNow() == .synced)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "text v2")
    #expect(!note.isDirty)
    #expect(note.baseVersion == 2)
    let row = await fake.row(id: id)!
    #expect(row.version == 2)
    #expect(try NotesCrypto.decryptNote(row.blob!, id: id, key: key) == "text v2")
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
        await fake.overwriteRow(id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("note \(index)", id: id, key: key))
    }

    #expect(await sync.syncNow() == .synced)
    let texts = try store.notes().sorted { $0.text < $1.text }.map(\.text)
    #expect(texts == (0..<5).map { "note \($0)" })
    #expect(await fake.changeCalls() == [0, 2, 4])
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
        await fake.overwriteRow(id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("note \(index)", id: id, key: key))
    }
    #expect(await firstSync.syncNow() == .synced)
    let cursorAfterFirst = try #require(try firstStore.syncValue(forKey: "cursor"))
    #expect(Int(cursorAfterFirst)! > 0)

    // A later sync with a reopened store continues from the saved cursor.
    let reopened = try LocalStore(path: path)
    let lateID = testID()
    await fake.overwriteRow(id: lateID, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("late", id: lateID, key: key))
    let lateSync = Sync(store: reopened, api: fake, masterKey: { key })
    #expect(await lateSync.syncNow() == .synced)
    // The reopened store continues from the saved cursor: the fourth changes
    // call starts at the cursor from before the reopen (the last call exists
    // because the server reports more=true on a full page).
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
    #expect(await sync.syncNow() == .synced)
    // Another device edits the note: the client pulls version 2, base 2.
    let v2Blob = try NotesCrypto.encryptNote("v2 text", id: newerID, key: key)
    await fake.overwriteRow(id: newerID, version: 2, deleted: false, blob: v2Blob)
    try store.createNote(id: lostID, text: "lost note", now: 2)
    #expect(await sync.syncNow() == .synced)
    #expect(try store.note(id: newerID)!.baseVersion == 2)

    // The server database was restored from an older snapshot: newer goes
    // back to version 1 with old text, the second note is gone entirely.
    let oldBlob = try NotesCrypto.encryptNote("old text", id: newerID, key: key)
    await fake.replaceEpoch("epoch-2", rows: [(newerID, 1, false, oldBlob)])

    // Resync: keep the newer local text, re-create the lost one on push.
    #expect(await sync.syncNow() == .waiting(2))
    let kept = try #require(try store.note(id: newerID))
    #expect(kept.text == "v2 text")
    #expect(kept.isDirty)
    #expect(kept.baseVersion == 1)
    let recreated = try #require(try store.note(id: lostID))
    #expect(recreated.isDirty)
    #expect(recreated.baseVersion == 0)

    #expect(await sync.syncNow() == .synced)
    let uploaded = try NotesCrypto.decryptNote(await fake.row(id: newerID)!.blob!, id: newerID, key: key)
    #expect(uploaded == "v2 text")
    let row = await fake.row(id: lostID)
    #expect(try NotesCrypto.decryptNote(row!.blob!, id: lostID, key: key) == "lost note")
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

    #expect(await sync.syncNow() == .synced)
    #expect(await fake.putCalls().isEmpty)
}

@Test func tombstoneDeleteRemovesRowAfterAcceptedPush() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "original", now: 1)
    #expect(await sync.syncNow() == .synced)
    try store.deleteNote(id: id, now: 2)

    #expect(await sync.syncNow() == .synced)
    #expect(try store.note(id: id) == nil)
    let row = await fake.row(id: id)!
    #expect(row.deleted)
    #expect(row.blob == nil)
}

@Test func changedKeyIDStopsSyncAndAsksToUnlock() async throws {
    let keychainKey = NotesCrypto.generateMasterKey()
    let currentKey = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    // The server's keyring was written by another device with another key.
    await fake.setKeyring(try makeKeyringData(key: currentKey))
    let (store, sync) = try makeClient(fake: fake, key: keychainKey)

    let id = testID()
    try store.createNote(id: id, text: "typed offline", now: 1)

    #expect(await sync.syncNow() == .needsUnlock)
    #expect(await fake.putCalls().isEmpty)
    // Local plaintext stays and stays dirty for the upload after unlock.
    let note = try #require(try store.note(id: id))
    #expect(note.text == "typed offline")
    #expect(note.isDirty)
}

@Test func undecryptableBlobEndsSyncWithoutMovingCursor() async throws {
    let key = NotesCrypto.generateMasterKey()
    let otherKey = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    // A blob encrypted under another key: the client cannot open it.
    await fake.overwriteRow(id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("opaque", id: id, key: otherKey))

    #expect(await sync.syncNow() == .failed("A note could not be decrypted."))
    #expect(try store.syncValue(forKey: "cursor") == nil)
    #expect(await fake.changeCalls() == [0])
}

// MARK: store rules

@Test func storeEditorRules() throws {
    let store = try LocalStore(path: tempStoreURL("editor"))
    let id = testID()
    try store.createNote(id: id, text: "first", now: 100)
    var note = try #require(try store.note(id: id))
    // base 0, never uploaded: dirty from the start.
    #expect(note.isDirty)
    #expect(note.baseVersion == 0 && note.localRev == 1 && note.syncedRev == 0)

    try store.setText(id: id, text: "second", now: 200)
    note = try #require(try store.note(id: id))
    #expect(note.text == "second")
    #expect(note.localRev == 2)
    #expect(note.updatedAt == 200)

    // Never-uploaded note: deleting removes the row.
    try store.deleteNote(id: id, now: 300)
    #expect(try store.note(id: id) == nil)

    // Uploaded note: deleting leaves a tombstone the list never shows.
    try store.createNote(id: id, text: "again", now: 400)
    try store.pushAccepted(id: id, rememberedRev: 1, version: 1)
    try store.deleteNote(id: id, now: 500)
    let tombstone = try #require(try store.note(id: id))
    #expect(tombstone.deleted)
    #expect(tombstone.isDirty)
    #expect(try store.notes().isEmpty)
}

@Test func storeListsNewestFirst() throws {
    let store = try LocalStore(path: tempStoreURL("order"))
    let a = testID()
    let b = testID()
    try store.createNote(id: a, text: "older", now: 100)
    try store.createNote(id: b, text: "newer", now: 200)
    #expect(try store.notes().map(\.id) == [b, a])
}

extension FakeNotesAPI {
    func setNetworkDown(_ down: Bool) { self.networkDown = down }
    func setLoseResponseAfterApply(_ lose: Bool) { self.loseResponseAfterApply = lose }
    func setEditDuringPut(_ hook: (@Sendable (String) -> Void)?) { self.editDuringPut = hook }
    func setEditDuringChanges(_ hook: (@Sendable () -> Void)?) { self.editDuringChanges = hook }
    func setMaxPageSize(_ size: Int) { self.maxPageSize = size }
}
