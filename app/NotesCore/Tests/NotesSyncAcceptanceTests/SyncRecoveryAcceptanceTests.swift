import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

@Test func anEditConflictKeepsBothTextsAndDoesNotLoop() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    try #require(try await store.setText(id: id, text: "mine v2", now: 2))

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try await store.note(id: id))
    #expect(note.text == "mine v2")
    let copies = try await store.notes().filter { $0.id != id }
    #expect(copies.count == 1)
    let copy = try #require(copies.first)
    let copyText = try #require(copy.text)
    #expect(copyText.hasPrefix("Conflicted copy of “mine v2”"))
    #expect(copyText.contains("theirs"))
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
    let row = await fake.row(id: copy.id)
    let uploaded = try #require(row?.blob)
    #expect(try NotesCrypto.decryptNote(uploaded, id: copy.id, key: key) == copy.text)

    #expect(await sync.syncNow() == .idle)
    #expect(try await store.notes().count == 2)
}

@Test func aLostResponseAfterTheServerAppliedAcceptsTheSameText() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "sent", now: 1)
    await fake.setLoseResponseAfterApply(true)
    #expect(await sync.syncNow() == .idle)
    await fake.setLoseResponseAfterApply(false)
    #expect(await fake.row(id: id)?.version == 1)
    #expect(try #require(try await store.note(id: id)).isDirty)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try await store.note(id: id))
    #expect(note.text == "sent")
    #expect(!note.isDirty)
    #expect(await fake.row(id: id)?.version == 1)
    #expect(try await store.notes().count == 1)
    #expect(await fake.putCalls() == [id, id])
}

@Test func aDirtyNoteSurvivesThePullWhileItsPushIsRejected() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 1, deleted: false, blob: theirs)
    try #require(try await store.setText(id: id, text: "mine v2", now: 2))
    await fake.setPutError(id: id, error: .badRequest)

    #expect(await sync.syncNow() == .failed("“mine v2” couldn't sync. Copy its text into a new note."))
    let note = try #require(try await store.note(id: id))
    #expect(note.text == "mine v2")
    #expect(note.isDirty)

    await fake.setPutError(id: id, error: nil)
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 2)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "mine v2")
}

@Test func aLocallyNewerNoteWinsOverAnOlderRestoredServerRowInTheSameSync() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    await fake.setLoseResponseAfterApply(true)
    try #require(try await store.setText(id: id, text: "v2", now: 2))
    #expect(await sync.syncNow() == .idle)
    await fake.setLoseResponseAfterApply(false)
    #expect(await sync.syncNow() == .idle)
    #expect(await fake.row(id: id)?.version == 2)

    let old = try NotesCrypto.encryptNote("v1", id: id, key: key)
    await fake.replaceEpoch("epoch-restore", rows: [(id: id, version: 1, deleted: false, blob: old)])

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try await store.note(id: id))
    #expect(note.text == "v2")
    #expect(!note.isDirty)
    #expect(try await store.notes().map(\.id) == [id])
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 2)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "v2")
}

@Test func aServerRestoreRecreatesTheNotesItLostInTheSameSync() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "precious", now: 1)
    #expect(await sync.syncNow() == .idle)
    await fake.replaceEpoch("epoch-restored", rows: [])

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id), "the sync that found the restore did not send the lost note back")
    #expect(row.version == 1)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "precious")
    #expect(try #require(try await store.note(id: id)).isDirty == false)
}

@Test func anUndecryptableNoteFailsTheSyncAndHoldsTheResumePoint() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    await fake.overwriteRow(id: id, version: 1, deleted: false, blob: Data([0x07, 0x01, 0x02, 0x03]))

    let first = await sync.syncNow()
    guard case .failed(let firstMessage) = first else {
        Issue.record("the sync did not fail on the undecryptable row: \(first)")
        return
    }
    #expect(firstMessage == "A note last edited 2 days ago couldn't be decrypted. Notes stopped syncing.")
    #expect(try await store.notes().isEmpty)
    #expect(await fake.changeCalls() == [0])

    let retried = await sync.syncNow()
    guard case .failed(let retriedMessage) = retried else {
        Issue.record("the retried sync did not fail on the undecryptable row: \(retried)")
        return
    }
    #expect(retriedMessage.hasPrefix("A note last edited "))
    #expect(retriedMessage.hasSuffix("Notes stopped syncing."))
    #expect(await fake.changeCalls() == [0, 0])
}

@Test func aBlobMovedBetweenNotesStopsTheSyncAndHoldsTheResumePoint() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let sealedFor = testID()
    let arrivesAs = testID()
    let blob = try NotesCrypto.encryptNote("another note's text", id: sealedFor, key: key)
    await fake.overwriteRow(id: arrivesAs, version: 1, deleted: false, blob: blob)

    let status = await sync.syncNow()
    guard case .failed(let message) = status else {
        Issue.record("the sync did not fail on the blob moved between notes: \(status)")
        return
    }
    #expect(message.hasPrefix("A note last edited "))
    #expect(message.hasSuffix("Notes stopped syncing."))
    #expect(try await store.notes().isEmpty)
    #expect(await fake.putCalls().isEmpty)
    #expect(await fake.changeCalls() == [0])
}

@Test func aPulledLockedNoteStoresTheServersBlobVerbatim() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    await fake.overwriteRow(id: id, version: 1, deleted: false, blob: blob)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try await store.note(id: id))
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

@Test func aMovedRowTakesNoLockedBlobAndTwoWritesLandTogether() async throws {
    let store = try await LocalStore.open(path: tempStoreURL("lock-guards"))
    let id = testID()
    let other = testID()
    let third = testID()
    try await store.createNote(id: id, text: "secret", now: 1)
    try await store.createNote(id: other, text: "plain", now: 2)
    try await store.createNote(id: third, text: "third", now: 2)
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try await lockNote(store, id, blob: blob, now: 3)

    let (relock, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    #expect(try await store.sealPlainNote(id: id, now: 4) { _ in relock } == false)
    #expect(
        try await store.replaceLockedBlobs([BlobChange(id: other, expected: blob, blob: relock)], now: 5).isEmpty)
    #expect(try await store.note(id: other)?.text == "plain")

    let (thirdBlob, _) = try makeLockedNoteData("third", id: third, password: "lock password 12")
    try await lockNote(store, third, blob: thirdBlob, now: 3)
    let (rewrapped, _) = try makeLockedNoteData("rewrapped", id: id, password: "lock password 12")
    let (seal, _) = try makeLockedNoteData("third", id: third, password: "lock password 12")
    #expect(
        try await store.replaceLockedBlobs(
            [BlobChange(id: id, expected: blob, blob: rewrapped), BlobChange(id: third, expected: thirdBlob, blob: seal)],
            now: 6) == [id, third])
    let note = try #require(try await store.note(id: id))
    #expect(note.blob == rewrapped)
    #expect(note.isDirty)
    #expect(note.updatedAt == 6)
    let sealed = try #require(try await store.note(id: third))
    #expect(sealed.isLocked)
    #expect(sealed.text == nil)
    #expect(sealed.blob == seal)
}

@Test func aRestoreDuringAnInFlightDeleteSurvivesTheAcceptedPush() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "keep", now: 1)
    #expect(await sync.syncNow() == .idle)
    let captured = try #require(try await store.note(id: id))
    _ = try #require(try await store.deleteNote(id: id, now: 2))

    await fake.setEditDuringPut { _ in
        do {
            try await store.restore(captured)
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

private final class ChangesDrop: NotesAPI, @unchecked Sendable {
    private let inner: FakeNotesAPI
    private let drop: Int
    private let failure: NotesAPIError
    private let lock = NSLock()
    private var calls = 0

    init(_ inner: FakeNotesAPI, drop: Int, failure: NotesAPIError = .network) {
        self.inner = inner
        self.drop = drop
        self.failure = failure
    }

    func changes(since: Int) async throws -> ChangesResponse {
        let callNumber = lock.withLock {
            calls += 1
            return calls
        }
        if callNumber == drop { throw failure }
        return try await inner.changes(since: since)
    }

    func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome {
        try await inner.putNote(id: id, baseVersion: baseVersion, content: content)
    }

    func keyring() async throws -> KeyringState {
        try await inner.keyring()
    }

    func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
        try await inner.putKeyring(baseVersion: baseVersion, blob: blob)
    }
}

@Test func aLockedDirtyNoteRebasesOntoTheMovedServerRowWithoutACopy() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "secret", now: 1)
    let (seal, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try await lockNote(store, id, blob: seal, now: 2)
    #expect(await sync.syncNow() == .idle)
    #expect(await fake.row(id: id)?.version == 1)

    let (moved, _) = try makeLockedNoteData("moved", id: id, password: "lock password 12")
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: moved)
    let (resealed, _) = try makeLockedNoteData("secret v2", id: id, password: "lock password 12")
    try await setLockedBlob(store, id, from: seal, blob: resealed, now: 3)

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try await store.note(id: id))
    #expect(note.blob == resealed)
    #expect(!note.isDirty)
    #expect(try await store.notes().count == 1)
    #expect(await fake.row(id: id)?.version == 3)
    #expect(await fake.row(id: id)?.blob == resealed)

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 3)
    #expect(row.blob == resealed)
    #expect(try #require(try await store.note(id: id)).isDirty == false)
    #expect(try await store.notes().count == 1)
}

@Test func aPlainEditMeetingAnotherDevicesLockKeepsTheLockAndUploadsTheEditAsACopyInOneSync() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    let (lock, _) = try makeLockedNoteData("locked elsewhere", id: id, password: "lock password 12")
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: lock)
    let lockedAt = try #require(await fake.row(id: id)).updatedAt
    try #require(try await store.setText(id: id, text: "mine v2", now: 2))

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try await store.note(id: id))
    #expect(note.blob == lock, "the plain edit replaced the other device's lock here")
    #expect(!note.isDirty)
    #expect(note.updatedAt == lockedAt)
    let row = try #require(await fake.row(id: id))
    #expect(row.blob == lock, "the plain edit replaced the other device's lock on the server")
    #expect(row.version == 2)

    let copy = try #require(try await store.notes().first { $0.id != id })
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .gmt
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    let date = formatter.string(from: Date(timeIntervalSince1970: Double(lockedAt) / 1000))
    #expect(copy.text == "Conflicted copy of “mine v2”, \(date)\n\nmine v2")
    #expect(copy.updatedAt == lockedAt)
    #expect(!copy.isDirty, "the copy did not go up in the same sync")
    let uploaded = try #require(await fake.row(id: copy.id)?.blob)
    #expect(try NotesCrypto.decryptNote(uploaded, id: copy.id, key: key) == copy.text)
    #expect(try await store.notes().count == 2)
}

@Test func aTombstoneLosingToAServerEditKeepsTheServerText() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)

    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    _ = try #require(try await store.deleteNote(id: id, now: 2))

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try await store.note(id: id))
    #expect(note.text == "theirs")
    #expect(!note.isDirty)
    #expect(try await store.notes().map(\.id) == [id])

    #expect(await sync.syncNow() == .idle)
    let pushes = await fake.putCalls()
    #expect(pushes == [id, id])
    #expect(await fake.row(id: id)?.version == 2)
}

@Test func aConflictAgainstNoRowRebasesOntoZeroAndCreates() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(1)
    let (store, _) = try await makeClient(fake: fake, key: key)
    let sync = Sync(
        store: store, api: ChangesDrop(fake, drop: 6), locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
        now: { testNow },
        masterKey: { key })

    let keptID = testID()
    let lostID = testID()
    try await store.createNote(id: keptID, text: "kept", now: 1)
    try await store.createNote(id: lostID, text: "precious", now: 2)
    #expect(await sync.syncNow() == .idle)

    let keptBlob = try NotesCrypto.encryptNote("kept", id: keptID, key: key)
    await fake.replaceEpoch(
        "epoch-restored",
        rows: [(id: keptID, version: 1, deleted: false, blob: keptBlob)])
    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try await store.note(id: lostID)).isDirty == false)

    try #require(try await store.setText(id: lostID, text: "edited offline", now: 3))
    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try await store.note(id: lostID)).text == "edited offline")

    let row = try #require(await fake.row(id: lostID))
    #expect(row.version == 1)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: lostID, key: key) == "edited offline")
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
    let calls = await fake.changeCalls()
    #expect(calls == [0, 1, 2, 2, 0, 1, 1, 2])
}

@Test func aFullResyncInterruptedMidWalkStillSweepsWhenItResumes() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(1)
    let (store, _) = try await makeClient(fake: fake, key: key)
    let sync = Sync(
        store: store, api: ChangesDrop(fake, drop: 7), locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
        now: { testNow },
        masterKey: { key })

    let keptID = testID()
    let otherID = testID()
    let lostID = testID()
    try await store.createNote(id: keptID, text: "kept", now: 1)
    try await store.createNote(id: otherID, text: "other", now: 2)
    try await store.createNote(id: lostID, text: "lost", now: 3)
    #expect(await sync.syncNow() == .idle)
    #expect(try await store.notes().allSatisfy { !$0.isDirty })

    let keptBlob = try NotesCrypto.encryptNote("kept", id: keptID, key: key)
    let otherBlob = try NotesCrypto.encryptNote("other", id: otherID, key: key)
    await fake.replaceEpoch(
        "epoch-restored",
        rows: [
            (id: keptID, version: 2, deleted: false, blob: keptBlob),
            (id: otherID, version: 2, deleted: false, blob: otherBlob),
        ])

    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try await store.note(id: lostID)).isDirty == false)
    #expect(try #require(try await store.note(id: keptID)).isDirty == false)

    #expect(await sync.syncNow() == .idle)
    let calls = await fake.changeCalls()
    #expect(Array(calls.prefix(8)) == [0, 1, 2, 3, 3, 0, 1, 2], "the interrupted walk did not resume where it stopped")
    let row = try #require(await fake.row(id: lostID), "the sweep's note did not go up in the sync that swept it")
    #expect(row.version == 1)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: lostID, key: key) == "lost")
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
}

@Test func aTooLargeNoteIsStillNamedWhenThePullGoesOffline() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, _) = try await makeClient(fake: fake, key: key)
    let sync = Sync(
        store: store, api: ChangesDrop(fake, drop: 1), locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
        now: { testNow },
        masterKey: { key })

    let id = testID()
    try await store.createNote(id: id, text: "too large", now: 1)
    await fake.setPutError(id: id, error: .tooLarge)

    #expect(await sync.syncNow() == .failed("“too large” is too large to sync. Shorten it or split it."))
    #expect(try #require(try await store.note(id: id)).isDirty)
}

@Test func aTombstoneSurvivesAnOlderRestoredServerRow() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    try #require(try await store.setText(id: id, text: "v2", now: 2))
    #expect(await sync.syncNow() == .idle)
    _ = try #require(try await store.deleteNote(id: id, now: 3))

    let old = try NotesCrypto.encryptNote("v1", id: id, key: key)
    await fake.replaceEpoch("epoch-restore", rows: [(id: id, version: 1, deleted: false, blob: old)])

    #expect(await sync.syncNow() == .idle)
    #expect(try await store.note(id: id) == nil)
    #expect(await fake.row(id: id)?.isDeleted == true)
}

@Test func anEditTypedDuringItsOwnUploadLeavesOneNoteAndNoConflictCopy() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    try #require(try await store.setText(id: id, text: "v2", now: 2))
    await fake.setEditDuringPut { _ in
        do {
            try #require(try await store.setText(id: id, text: "v3", now: 3))
        } catch {
            Issue.record("the in-flight edit failed: \(error)")
        }
    }
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try await store.note(id: id))
    #expect(note.text == "v3")
    #expect(note.isDirty)
    let uploaded = try #require(await fake.row(id: id))
    #expect(try NotesCrypto.decryptNote(try #require(uploaded.blob), id: id, key: key) == "v2")

    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .idle)
    #expect(try await store.notes().map(\.text) == ["v3"])
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
    let row = try #require(await fake.row(id: id))
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "v3")
}

@Test func anEditDuringThePullKeepsTheTypedText() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)

    await fake.setChangesWait {
        do {
            try #require(try await store.setText(id: id, text: "mine", now: 2))
        } catch {
            Issue.record("the in-flight edit failed: \(error)")
        }
    }
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try await store.note(id: id))
    #expect(note.text == "mine")
    #expect(note.isDirty)

    await fake.setChangesWait(nil)
    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try await store.note(id: id)).text == "mine")
    #expect(try await store.notes().filter { $0.text?.contains("theirs") == true }.count == 1)
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
    let row = try #require(await fake.row(id: id))
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "mine")
}

@Test func aPulledNoteCarriesTheServersEditTime() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    await fake.overwriteRow(
        id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("from elsewhere", id: id, key: key))
    #expect(await sync.syncNow() == .idle)
    let serverRow = try #require(await fake.row(id: id))
    #expect(try await store.note(id: id)?.updatedAt == serverRow.updatedAt)

    await fake.overwriteRow(
        id: id, version: 2, deleted: false, blob: try NotesCrypto.encryptNote("edited elsewhere", id: id, key: key))
    #expect(await sync.syncNow() == .idle)
    let editedRow = try #require(await fake.row(id: id))
    #expect(try await store.note(id: id)?.updatedAt == editedRow.updatedAt)
}

@Test func anEditToALaterNoteDuringAnEarlierUploadGoesUpWithItsLatestText() async throws {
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
            try #require(try await store.setText(id: later, text: "v2 typed during the upload", now: 3))
        } catch {
            Issue.record("the edit during the earlier upload failed: \(error)")
        }
    }

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: later))
    let uploaded = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(uploaded, id: later, key: key) == "v2 typed during the upload")
    let note = try #require(try await store.note(id: later))
    #expect(note.text == "v2 typed during the upload")
    #expect(!note.isDirty)
    #expect(try await store.notes().map(\.id).sorted() == [first, later].sorted())
}

@Test func aConflictCopysLineDatesTheServersEditToTheMinute() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    // A zone no device is likely in: dated in the device's instead, the line would differ on any machine.
    let zone = try #require(TimeZone(identifier: "Pacific/Kiritimati"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let store = try await LocalStore.open(path: tempStoreURL("conflict-copy-line"))
    let sync = Sync(
        store: store, api: fake, locale: .autoupdatingCurrent, calendar: calendar, now: { testNow }, masterKey: { key })

    let id = testID()
    try await store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    try #require(try await store.setText(id: id, text: "mine v2", now: 2))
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

@Test func aConflictCopysLineQuotesTheTitleAsTheListShowsIt() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    await fake.overwriteRow(
        id: id, version: 2, deleted: false, blob: try NotesCrypto.encryptNote("theirs", id: id, key: key))
    try #require(try await store.setText(id: id, text: "## Trip **plan** with [maps](https://example.com)", now: 2))
    #expect(await sync.syncNow() == .idle)

    let copy = try #require(try await store.notes().first { $0.id != id })
    #expect(try #require(copy.text).hasPrefix("Conflicted copy of “Trip plan with maps”, "))
}

@Test func aConflictCopyTookTheServersEditTime() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    let serverEditedAt = try #require(await fake.row(id: id)).updatedAt
    try #require(try await store.setText(id: id, text: "mine v2", now: 5_000))
    #expect(await sync.syncNow() == .idle)

    let copy = try #require(try await store.notes().first { $0.id != id })
    #expect(copy.updatedAt == serverEditedAt)
}

@Test func aNoteBackFromALostDeleteCarriesTheServersEditTime() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    _ = try #require(try await store.deleteNote(id: id, now: 2))

    #expect(await sync.syncNow() == .idle)
    #expect(try await store.note(id: id)?.updatedAt == (try #require(await fake.row(id: id))).updatedAt)
}

@Test func anOlderRestoredServerDeleteDoesNotRemoveANewerLocalNote() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try await makeClient(fake: fake, key: key)

    let id = testID()
    try await store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("v2 from elsewhere", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    #expect(await sync.syncNow() == .idle)

    await fake.replaceEpoch("epoch-restore", rows: [(id: id, version: 1, deleted: true, blob: nil)])

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try await store.note(id: id))
    #expect(note.text == "v2 from elsewhere")
    #expect(!note.isDirty, "the kept note did not go up in the sync that found the restore")
    let row = try #require(await fake.row(id: id))
    #expect(!row.isDeleted)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "v2 from elsewhere")
}

@Test func aResyncKeepsTheNoteArrivingOnItsLastPage() async throws {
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
    #expect(try await store.notes().allSatisfy { !$0.isDirty })

    let restored = try ids.enumerated().map {
        (id: $1, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("note \($0)", id: $1, key: key))
    }
    await fake.replaceEpoch("epoch-restored", rows: restored)

    #expect(await sync.syncNow() == .idle)
    let calls = await fake.changeCalls()
    #expect(calls == [0, 2, 3, 0, 2])
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
}

@Test func aSecondRestoreDuringAnInterruptedResyncSweepsWhatTheFirstWalkSaw() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(1)
    let (store, _) = try await makeClient(fake: fake, key: key)
    let sync = Sync(
        store: store, api: ChangesDrop(fake, drop: 6), locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
        now: { testNow },
        masterKey: { key })

    let keptID = testID()
    let lostID = testID()
    try await store.createNote(id: keptID, text: "kept", now: 1)
    try await store.createNote(id: lostID, text: "precious", now: 2)
    #expect(await sync.syncNow() == .idle)

    let keptBlob = try NotesCrypto.encryptNote("kept", id: keptID, key: key)
    await fake.replaceEpoch("epoch-restore-1", rows: [(id: keptID, version: 1, deleted: false, blob: keptBlob)])
    #expect(await sync.syncNow() == .idle)

    let lostBlob = try NotesCrypto.encryptNote("precious", id: lostID, key: key)
    await fake.replaceEpoch("epoch-restore-2", rows: [(id: lostID, version: 1, deleted: false, blob: lostBlob)])

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: keptID), "the swept note did not go up in the sync that swept it")
    #expect(row.version == 1)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: keptID, key: key) == "kept")
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
}

@Test func aChangesPageTheServerRefusesEndsTheSyncAsOneThatRetries() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, _) = try await makeClient(fake: fake, key: key)
    let sync = Sync(
        store: store, api: ChangesDrop(fake, drop: 1, failure: .badRequest), locale: .autoupdatingCurrent,
        calendar: .autoupdatingCurrent, now: { testNow }, masterKey: { key })

    let id = testID()
    try await store.createNote(id: id, text: "typed", now: 1)

    #expect(await sync.syncNow() == .retrying("Notes couldn't sync. It will try again."))
    #expect(try #require(try await store.note(id: id)).isDirty == false)
}

@Test func aLockedBlobWriteAgainstABlobTheRowNoLongerHoldsLandsNothing() async throws {
    let store = try await LocalStore.open(path: tempStoreURL("lock-stale-blob"))
    let id = testID()
    try await store.createNote(id: id, text: "secret", now: 1)
    let (held, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try await lockNote(store, id, blob: held, now: 2)
    let (stale, _) = try makeLockedNoteData("an older seal", id: id, password: "lock password 12")
    let (relocked, _) = try makeLockedNoteData("relocked", id: id, password: "lock password 12")

    #expect(try await store.replaceLockedBlobs([BlobChange(id: id, expected: stale, blob: relocked)], now: 3).isEmpty)
    let note = try #require(try await store.note(id: id))
    #expect(note.blob == held)
    #expect(note.updatedAt == 2)
}

@Test func aOnePageResyncSweepsWhatAnInterruptedWalkHadSeen() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(1)
    let (store, _) = try await makeClient(fake: fake, key: key)
    let sync = Sync(
        store: store, api: ChangesDrop(fake, drop: 6), locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
        now: { testNow },
        masterKey: { key })

    let keptID = testID()
    let lostID = testID()
    try await store.createNote(id: keptID, text: "kept", now: 1)
    try await store.createNote(id: lostID, text: "precious", now: 2)
    #expect(await sync.syncNow() == .idle)
    #expect(await fake.changeCalls() == [0, 1, 2])

    let keptBlob = try NotesCrypto.encryptNote("kept", id: keptID, key: key)
    await fake.replaceEpoch("epoch-restore-1", rows: [(id: keptID, version: 1, deleted: false, blob: keptBlob)])
    #expect(await sync.syncNow() == .idle)

    // One page this time, so the sweep that ends it finds the id list the interrupted walk left.
    let lostBlob = try NotesCrypto.encryptNote("precious", id: lostID, key: key)
    await fake.setMaxPageSize(2)
    await fake.replaceEpoch("epoch-restore-2", rows: [(id: lostID, version: 1, deleted: false, blob: lostBlob)])

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: keptID), "the swept note did not go up in the sync that swept it")
    #expect(row.version == 1)
    #expect(try await store.notes().allSatisfy { !$0.isDirty })
}

@Test func aRebaseLeftByARunThatWentOfflineWaitsForTheNextSync() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let store = try await LocalStore.open(path: tempStoreURL("offline-after-rebase"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let sync = Sync(
        store: store, api: ChangesDrop(fake, drop: 2), locale: Locale(identifier: "en_US"), calendar: calendar, now: { testNow },
        masterKey: { key })

    let id = testID()
    try await store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    await fake.overwriteRow(id: id, version: 2, deleted: true, blob: nil)
    try #require(try await store.setText(id: id, text: "mine v2", now: 2))

    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try await store.note(id: id)).isDirty)
    #expect(await fake.row(id: id)?.isDeleted == true)

    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try await store.note(id: id)).isDirty == false)
    let row = try #require(await fake.row(id: id))
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "mine v2")
}

@Test func aCancelledChangesRequestEndsTheSyncAsOneThatRetries() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let store = try await LocalStore.open(path: tempStoreURL("cancelled-changes"))
    let sync = Sync(
        store: store, api: ChangesDrop(fake, drop: 1, failure: .cancelled), locale: Locale(identifier: "en_US"),
        calendar: .current, now: { testNow }, masterKey: { key })

    #expect(await sync.syncNow() == .retrying("Notes couldn't sync. It will try again."))
}
