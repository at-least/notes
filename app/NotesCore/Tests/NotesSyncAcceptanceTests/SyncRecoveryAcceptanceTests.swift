// Acceptance tests for the sync recovery paths: conflicts, lost responses,
// server restores, undecryptable rows, and the store's lock guards. Like
// SyncAcceptanceTests, each enters through Sync and LocalStore's public API
// and reads back through it, with the server faked in process.
import CryptoKit
import Foundation
import NotesAPI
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
    #expect(try #require(try store.note(id: id)).isDirty)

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
    #expect(await sync.syncNow() == .failed("“mine v2” couldn't sync. Copy its text into a new note."))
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
    // The older text is not a rival edit: no conflict copy is made.
    #expect(try store.notes().map(\.id) == [id])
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
    #expect(try #require(try store.note(id: id)).isDirty)

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 1)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "precious")
    #expect(try #require(try store.note(id: id)).isDirty == false)
}

@Test func anUndecryptableNoteFailsTheSyncAndHoldsTheCursor() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    await fake.overwriteRow(id: id, version: 1, deleted: false, blob: Data([0x07, 0x01, 0x02, 0x03]))

    // The message names the row by its arrival; the date is the locale's,
    // so the stable words pin at the message's ends.
    let first = await sync.syncNow()
    guard case .failed(let firstMessage) = first else {
        Issue.record("the sync did not fail on the undecryptable row: \(first)")
        return
    }
    #expect(firstMessage.hasPrefix("A note received "))
    #expect(firstMessage.hasSuffix("Notes stopped syncing."))
    #expect(try store.notes().isEmpty)
    #expect(await fake.changeCalls() == [0])

    // The cursor never passed the unreadable row, so the retry asks for the
    // same page again.
    let retried = await sync.syncNow()
    guard case .failed(let retriedMessage) = retried else {
        Issue.record("the retried sync did not fail on the undecryptable row: \(retried)")
        return
    }
    #expect(retriedMessage.hasPrefix("A note received "))
    #expect(retriedMessage.hasSuffix("Notes stopped syncing."))
    #expect(await fake.changeCalls() == [0, 0])
}

/// A blob sealed for one note cannot be read under another note's id: the
/// note box is bound to the note (its id is the AAD), so a row that moves
/// or swaps blobs between notes stops the sync like any unreadable row —
/// nothing of the page is written and the cursor holds.
@Test func aBlobMovedBetweenNotesStopsTheSyncAndHoldsTheCursor() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let sealedFor = testID()
    let arrivesAs = testID()
    let blob = try NotesCrypto.encryptNote("another note's text", id: sealedFor, key: key)
    await fake.overwriteRow(id: arrivesAs, version: 1, deleted: false, blob: blob)

    let status = await sync.syncNow()
    guard case .failed(let message) = status else {
        Issue.record("the sync did not fail on the blob moved between notes: \(status)")
        return
    }
    #expect(message.hasPrefix("A note received "))
    #expect(message.hasSuffix("Notes stopped syncing."))
    #expect(try store.notes().isEmpty)
    #expect(await fake.putCalls().isEmpty)
    // The cursor never passed the unreadable row, so the retry asks for the
    // same page again.
    #expect(await fake.changeCalls() == [0])
}

@Test func aPulledLockedNoteStoresTheServersBlobVerbatim() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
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

/// A moved row takes no blob, and two writes in one call land together.
///
/// The all-or-nothing of a mid-transaction throw is untested here: no
/// store-level failure is reachable through the entry points alone.
@Test func aMovedRowTakesNoLockedBlobAndTwoWritesLandTogether() throws {
    let store = try LocalStore(path: tempStoreURL("lock-guards"))
    let id = testID()
    let other = testID()
    let third = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    try store.createNote(id: other, text: "plain", now: 2)
    try store.createNote(id: third, text: "third", now: 2)
    let (blob, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try lockNote(store, id, blob: blob, now: 3)

    // A second seal of the locked row, and a blob for a row whose expected
    // blob is not what it holds (a plain row): neither lands, and neither is
    // an error.
    let (relock, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    #expect(try store.sealPlainNote(id: id, now: 4) { _ in relock } == false)
    #expect(
        try store.replaceLockedBlobs([BlobChange(id: other, expected: blob, blob: relock)], now: 5).isEmpty)
    #expect(try store.note(id: other)?.text == "plain")

    // The writes that land: two swaps, each against the blob its row
    // holds, in one call.
    let (thirdBlob, _) = try makeLockedNoteData("third", id: third, password: "lock password 12")
    try lockNote(store, third, blob: thirdBlob, now: 3)
    let (rewrapped, _) = try makeLockedNoteData("rewrapped", id: id, password: "lock password 12")
    let (seal, _) = try makeLockedNoteData("third", id: third, password: "lock password 12")
    #expect(
        try store.replaceLockedBlobs(
            [BlobChange(id: id, expected: blob, blob: rewrapped), BlobChange(id: third, expected: thirdBlob, blob: seal)],
            now: 6) == [id, third])
    let note = try #require(try store.note(id: id))
    #expect(note.blob == rewrapped)
    #expect(note.isDirty)
    #expect(note.updatedAt == 6)
    let sealed = try #require(try store.note(id: third))
    #expect(sealed.isLocked)
    #expect(sealed.text == nil)
    #expect(sealed.blob == seal)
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
        do {
            try store.restoreNote(captured)
        } catch {
            Issue.record("the in-flight restore failed: \(error)")
        }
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

/// Drops the `drop`-th `changes` call and forwards everything else: a walk
/// that has committed its first resync page then loses the network mid-walk.
private final class ChangesDrop: NotesAPI, @unchecked Sendable {
    private let inner: FakeNotesAPI
    private let drop: Int
    /// What the dropped call fails with.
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

    func getKeyring() async throws -> KeyringState {
        try await inner.getKeyring()
    }

    func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
        try await inner.putKeyring(baseVersion: baseVersion, blob: blob)
    }
}

@Test func aLockedDirtyNoteRebasesOntoTheMovedServerRowWithoutACopy() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "secret", now: 1)
    let (seal, _) = try makeLockedNoteData("secret", id: id, password: "lock password 12")
    try lockNote(store, id, blob: seal, now: 2)
    #expect(await sync.syncNow() == .idle)
    #expect(await fake.row(id: id)?.version == 1)

    // Another device seals a different text over the row while this device
    // reseals its open copy (the app's edit of an open locked note): the
    // row is dirty at base 1 while the server sits at version 2.
    let (moved, _) = try makeLockedNoteData("moved", id: id, password: "lock password 12")
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: moved)
    let (resealed, _) = try makeLockedNoteData("secret v2", id: id, password: "lock password 12")
    try setLockedBlob(store, id, from: seal, blob: resealed, now: 3)

    // The sealed blobs cannot be compared or merged, so the push rebases
    // onto the server's version and stays dirty: a locked note makes no
    // conflict copy, and the move is not acked away.
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.blob == resealed)
    #expect(note.isDirty)
    #expect(try store.notes().count == 1)
    #expect(await fake.row(id: id)?.version == 2)
    #expect(await fake.row(id: id)?.blob == moved)

    // The rebased push wins on the retry — base 2 now applies — with no
    // loop and still no copy.
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: id))
    #expect(row.version == 3)
    #expect(row.blob == resealed)
    #expect(try #require(try store.note(id: id)).isDirty == false)
    #expect(try store.notes().count == 1)
}

@Test func aTombstoneLosingToAServerEditKeepsTheServerText() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)

    // Another device edits the note; this device deletes its copy offline.
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    try store.deleteNote(id: id, now: 2)

    // The edit outranks the delete: the server's text comes back as the
    // note, clean — the row is not a tombstone any more, and the server's
    // version stands with nothing more to upload.
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "theirs")
    #expect(!note.isDirty)
    #expect(try store.notes().map(\.id) == [id])

    #expect(await sync.syncNow() == .idle)
    let pushes = await fake.putCalls()
    #expect(pushes == [id, id])
    #expect(await fake.row(id: id)?.version == 2)
}

@Test func aConflictAgainstNoRowRebasesOntoZeroAndCreates() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(1)
    let (store, _) = try makeClient(fake: fake, key: key)
    // Calls 1–3 are the first sync's paged pull; calls 4–6 are the restored
    // walk — the probe, the refetch from zero, and the dropped second page.
    let sync = Sync(store: store, api: ChangesDrop(fake, drop: 6), masterKey: { key })

    let keptID = testID()
    let lostID = testID()
    try store.createNote(id: keptID, text: "kept", now: 1)
    try store.createNote(id: lostID, text: "precious", now: 2)
    #expect(await sync.syncNow() == .idle)

    // The restore keeps one note and loses the other; the one-row pages
    // make the walk two pages, and it drops before its sweep can run.
    let keptBlob = try NotesCrypto.encryptNote("kept", id: keptID, key: key)
    await fake.replaceEpoch(
        "epoch-restored",
        rows: [(id: keptID, version: 1, deleted: false, blob: keptBlob)])
    #expect(await sync.syncNow() == .idle)
    // The sweep never ran: the lost note is still clean on its old base.
    #expect(try #require(try store.note(id: lostID)).isDirty == false)

    // An offline edit while the server holds no row for the note: the next
    // sync's push — which runs before the pull — conflicts against a null
    // current, and the note rebases onto zero and stays dirty.
    try store.setText(id: lostID, text: "edited offline", now: 3)
    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try store.note(id: lostID)).isDirty)
    #expect(try #require(try store.note(id: lostID)).text == "edited offline")

    // Rebased onto zero, the next push creates the note, and the resumed
    // walk has swept nothing else.
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: lostID))
    #expect(row.version == 1)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: lostID, key: key) == "edited offline")
    #expect(try store.notes().allSatisfy { !$0.isDirty })
    let calls = await fake.changeCalls()
    #expect(calls == [0, 1, 2, 2, 0, 1, 1, 2])
}

@Test func aFullResyncInterruptedMidWalkStillSweepsWhenItResumes() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(1)
    let (store, _) = try makeClient(fake: fake, key: key)
    // Calls 1–4 are the first walk (page size one, so its last page claims
    // more and the walk ends on an empty page); call 5 probes the restored
    // epoch, call 6 refetches from 0 and commits the first resync page, and
    // call 7 — the one dropped — would have fetched the second.
    let sync = Sync(store: store, api: ChangesDrop(fake, drop: 7), masterKey: { key })

    let keptID = testID()
    let otherID = testID()
    let lostID = testID()
    try store.createNote(id: keptID, text: "kept", now: 1)
    try store.createNote(id: otherID, text: "other", now: 2)
    try store.createNote(id: lostID, text: "lost", now: 3)
    #expect(await sync.syncNow() == .idle)
    #expect(try store.notes().allSatisfy { !$0.isDirty })

    // The restore keeps the kept and other notes and loses the lost one; the
    // walk pages one row at a time, so the sweep can only land on the walk's
    // last page.
    let keptBlob = try NotesCrypto.encryptNote("kept", id: keptID, key: key)
    let otherBlob = try NotesCrypto.encryptNote("other", id: otherID, key: key)
    await fake.replaceEpoch(
        "epoch-restored",
        rows: [
            (id: keptID, version: 2, deleted: false, blob: keptBlob),
            (id: otherID, version: 2, deleted: false, blob: otherBlob),
        ])

    // The walk commits the kept row's page (.start, no sweep), then the
    // network drops before the other row's page: the sync fails silently and
    // nothing has swept.
    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try store.note(id: lostID)).isDirty == false)
    #expect(try #require(try store.note(id: keptID)).isDirty == false)

    // The resumed walk continues from the committed page's cursor, fetches
    // the other row's page, finishes, and sweeps: the lost note is marked
    // for re-creation, the kept and other notes untouched.
    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try store.note(id: lostID)).isDirty)
    #expect(try #require(try store.note(id: otherID)).isDirty == false)
    #expect(try #require(try store.note(id: keptID)).isDirty == false)
    // Sinces 0,1,2,3: the first walk — page size one, so its last page
    // claims more and the walk ends on an empty page. 3: the restore probe
    // (the restored rows sit below the cursor). 0: the refetch that commits
    // the first resync page. 1: the dropped request never reached the fake,
    // and the resumed walk's own request, from the committed page's cursor
    // rather than from before the crash. 2: the empty page that ends the
    // resumed walk and fires its sweep.
    let calls = await fake.changeCalls()
    #expect(calls == [0, 1, 2, 3, 3, 0, 1, 2])

    // The next push re-creates the lost note on the server.
    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: lostID))
    #expect(row.version == 1)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: lostID, key: key) == "lost")
    #expect(try store.notes().allSatisfy { !$0.isDirty })
}

/// A 413 in the push is still named when the pull then loses the network:
/// the silence of idle is for being offline, not for a note that will not
/// sync until the user acts.
@Test func aTooLargeNoteIsStillNamedWhenThePullGoesOffline() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, _) = try makeClient(fake: fake, key: key)
    let sync = Sync(store: store, api: ChangesDrop(fake, drop: 1), masterKey: { key })

    let id = testID()
    try store.createNote(id: id, text: "too large", now: 1)
    await fake.setPutError(id: id, error: .tooLarge)

    #expect(await sync.syncNow() == .failed("“too large” is too large to sync. Shorten it or split it."))
    #expect(try #require(try store.note(id: id)).isDirty)
}

/// A local delete outranks an older server row: the tombstone rebases onto
/// the restored row's version and the delete lands, instead of the older
/// text coming back as the note.
@Test func aTombstoneSurvivesAnOlderRestoredServerRow() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    try store.setText(id: id, text: "v2", now: 2)
    #expect(await sync.syncNow() == .idle)
    try store.deleteNote(id: id, now: 3)

    let old = try NotesCrypto.encryptNote("v1", id: id, key: key)
    await fake.replaceEpoch("epoch-restore", rows: [(id: id, version: 1, deleted: false, blob: old)])

    #expect(await sync.syncNow() == .idle)
    #expect(try store.notes().isEmpty)
    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id) == nil)
    #expect(await fake.row(id: id)?.deleted == true)
}

/// An edit that lands while the note's own upload is in flight is not
/// acked away: the note stays dirty and the pull must not replace the typed
/// text with the row just uploaded.
@Test func anEditDuringTheUploadKeepsTheTypedText() async throws {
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
            try store.setText(id: id, text: "v3", now: 3)
        } catch {
            Issue.record("the in-flight edit failed: \(error)")
        }
    }
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "v3")
    #expect(note.isDirty)
    let uploaded = try #require(await fake.row(id: id))
    #expect(try NotesCrypto.decryptNote(try #require(uploaded.blob), id: id, key: key) == "v2")

    // The typed text goes up on the next sync and nothing is lost: v2 —
    // the device's own earlier text — survives as the conflict copy.
    await fake.setEditDuringPut(nil)
    #expect(await sync.syncNow() == .idle)
    #expect(await sync.syncNow() == .idle)
    #expect(try store.notes().filter { $0.text?.contains("v2") == true }.count == 1)
    #expect(try store.notes().allSatisfy { !$0.isDirty })
    let row = try #require(await fake.row(id: id))
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "v3")
}

/// An edit that lands while the pull is in flight is kept: the edit makes
/// the note dirty before the page is applied, the pull leaves a dirty note
/// alone, and the next push resolves the server's row as an edit conflict.
@Test func anEditDuringThePullKeepsTheTypedText() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)

    await fake.setChangesWait {
        do {
            try store.setText(id: id, text: "mine", now: 2)
        } catch {
            Issue.record("the in-flight edit failed: \(error)")
        }
    }
    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "mine")
    #expect(note.isDirty)

    // The push then meets the server's edit: both texts survive, the
    // typed one under the note's own id.
    await fake.setChangesWait(nil)
    #expect(await sync.syncNow() == .idle)
    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try store.note(id: id)).text == "mine")
    #expect(try store.notes().filter { $0.text?.contains("theirs") == true }.count == 1)
    #expect(try store.notes().allSatisfy { !$0.isDirty })
    let row = try #require(await fake.row(id: id))
    #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "mine")
}

/// A pulled row carries the server's edit time: the list orders a note
/// received from another device by when it was edited there.
@Test func aPulledNoteCarriesTheServersEditTime() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    await fake.overwriteRow(
        id: id, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("from elsewhere", id: id, key: key))
    #expect(await sync.syncNow() == .idle)
    let serverRow = try #require(await fake.row(id: id))
    #expect(try store.note(id: id)?.updatedAt == serverRow.updatedAt)

    await fake.overwriteRow(
        id: id, version: 2, deleted: false, blob: try NotesCrypto.encryptNote("edited elsewhere", id: id, key: key))
    #expect(await sync.syncNow() == .idle)
    let editedRow = try #require(await fake.row(id: id))
    #expect(try store.note(id: id)?.updatedAt == editedRow.updatedAt)
}

/// A note edited while an earlier note uploads goes up with its latest text
/// and guard, instead of as the snapshot's text that the guard then refuses
/// and the next sync turns into a conflict copy of the device's own earlier
/// text.
@Test func anEditToALaterNoteDuringAnEarlierUploadGoesUpWithItsLatestText() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let first = testID()
    let later = testID()
    try store.createNote(id: first, text: "first", now: 1)
    try store.createNote(id: later, text: "v1", now: 2)
    await fake.setEditDuringPut { id in
        guard id == first else { return }
        do {
            try store.setText(id: later, text: "v2 typed during the upload", now: 3)
        } catch {
            Issue.record("the edit during the earlier upload failed: \(error)")
        }
    }

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: later))
    let uploaded = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(uploaded, id: later, key: key) == "v2 typed during the upload")
    let note = try #require(try store.note(id: later))
    #expect(note.text == "v2 typed during the upload")
    #expect(!note.isDirty)
    // Nothing of the device's own text became a conflict copy.
    #expect(try store.notes().map(\.id).sorted() == [first, later].sorted())
}

/// The copy's line carries the server row's edit time in the device's zone, numeric to the minute: the
/// user tells one copy from another by it.
@Test func aConflictCopysLineDatesTheServersEditToTheMinute() async throws {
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

    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone.current
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    let serverEditedAt = try #require(await fake.row(id: id)).updatedAt
    let date = formatter.string(from: Date(timeIntervalSince1970: Double(serverEditedAt) / 1000))
    let copy = try #require(try store.notes().first { $0.id != id })
    #expect(copy.text == "Conflicted copy of “mine v2”, \(date)\n\ntheirs")
}

/// The copy took the server row's edit time, not the local note's: the list places it by when it was edited
/// there.
@Test func aConflictCopyTookTheServersEditTime() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    try store.setText(id: id, text: "mine v2", now: 5_000)
    #expect(await sync.syncNow() == .idle)

    let serverEditedAt = try #require(await fake.row(id: id)).updatedAt
    let copy = try #require(try store.notes().first { $0.id != id })
    #expect(copy.updatedAt == serverEditedAt)
}

/// A note back from a lost delete is dated by the server's edit: it is the server's row now.
@Test func aNoteBackFromALostDeleteCarriesTheServersEditTime() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "mine", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("theirs", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    try store.deleteNote(id: id, now: 2)

    #expect(await sync.syncNow() == .idle)
    #expect(try store.note(id: id)?.updatedAt == (try #require(await fake.row(id: id))).updatedAt)
}

/// A restored server's older delete does not remove a newer local note: the note rebases onto it, stays dirty,
/// and the next push un-deletes it there.
@Test func anOlderRestoredServerDeleteDoesNotRemoveANewerLocalNote() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, sync) = try makeClient(fake: fake, key: key)

    let id = testID()
    try store.createNote(id: id, text: "v1", now: 1)
    #expect(await sync.syncNow() == .idle)
    let theirs = try NotesCrypto.encryptNote("v2 from elsewhere", id: id, key: key)
    await fake.overwriteRow(id: id, version: 2, deleted: false, blob: theirs)
    #expect(await sync.syncNow() == .idle)

    // The server comes back from a backup taken after the note was deleted at version 1.
    await fake.replaceEpoch("epoch-restore", rows: [(id: id, version: 1, deleted: true, blob: nil)])

    #expect(await sync.syncNow() == .idle)
    let note = try #require(try store.note(id: id))
    #expect(note.text == "v2 from elsewhere")
    #expect(note.isDirty)

    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try store.note(id: id)).isDirty == false)
    let row = try #require(await fake.row(id: id))
    #expect(!row.deleted)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: id, key: key) == "v2 from elsewhere")
}

/// A resync's last page still counts: a clean note that arrives there is not swept as lost.
@Test func aResyncKeepsTheNoteArrivingOnItsLastPage() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(2)
    let (store, sync) = try makeClient(fake: fake, key: key)

    var ids: [String] = []
    for index in 0..<3 {
        let id = testID()
        ids.append(id)
        try store.createNote(id: id, text: "note \(index)", now: index + 1)
    }
    #expect(await sync.syncNow() == .idle)
    #expect(try store.notes().allSatisfy { !$0.isDirty })

    let restored = try ids.enumerated().map {
        (id: $1, version: 1, deleted: false, blob: try NotesCrypto.encryptNote("note \($0)", id: $1, key: key))
    }
    // The walk is two pages, and the second holds one row: the last page is not an empty one.
    await fake.replaceEpoch("epoch-restored", rows: restored)

    #expect(await sync.syncNow() == .idle)
    let calls = await fake.changeCalls()
    // Sinces 0, 2: the first walk's two pages. 3: the restore probe. 0, 2: the walk begun afresh, its
    // second page one row long.
    #expect(calls == [0, 2, 3, 0, 2])
    #expect(try store.notes().allSatisfy { !$0.isDirty })
}

/// A second restore during an interrupted resync starts the id list afresh: a note the first walk saw and the
/// second restore lost is swept, so the next push re-creates it.
@Test func aSecondRestoreDuringAnInterruptedResyncSweepsWhatTheFirstWalkSaw() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    await fake.setMaxPageSize(1)
    let (store, _) = try makeClient(fake: fake, key: key)
    // Calls 1–3 are the first walk; call 4 probes the first restore; call 5 refetches from 0 and commits the
    // resync's first page; call 6, the one dropped, would have fetched the second.
    let sync = Sync(store: store, api: ChangesDrop(fake, drop: 6), masterKey: { key })

    let keptID = testID()
    let lostID = testID()
    try store.createNote(id: keptID, text: "kept", now: 1)
    try store.createNote(id: lostID, text: "precious", now: 2)
    #expect(await sync.syncNow() == .idle)

    // The first restore keeps one note; its walk commits one page, then the network drops.
    let keptBlob = try NotesCrypto.encryptNote("kept", id: keptID, key: key)
    await fake.replaceEpoch("epoch-restore-1", rows: [(id: keptID, version: 1, deleted: false, blob: keptBlob)])
    #expect(await sync.syncNow() == .idle)

    // The second restore, before the walk resumed, keeps the other note alone.
    let lostBlob = try NotesCrypto.encryptNote("precious", id: lostID, key: key)
    await fake.replaceEpoch("epoch-restore-2", rows: [(id: lostID, version: 1, deleted: false, blob: lostBlob)])

    #expect(await sync.syncNow() == .idle)
    #expect(try #require(try store.note(id: keptID)).isDirty)
    #expect(try #require(try store.note(id: lostID)).isDirty == false)

    #expect(await sync.syncNow() == .idle)
    let row = try #require(await fake.row(id: keptID))
    #expect(row.version == 1)
    let blob = try #require(row.blob)
    #expect(try NotesCrypto.decryptNote(blob, id: keptID, key: key) == "kept")
    #expect(try store.notes().allSatisfy { !$0.isDirty })
}

/// A changes page the server refuses ends the sync as one that retries: the contract has no 400 there, so
/// no note is named, and nothing is lost.
@Test func aChangesPageTheServerRefusesEndsTheSyncAsOneThatRetries() async throws {
    let key = NotesCrypto.generateMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let (store, _) = try makeClient(fake: fake, key: key)
    let sync = Sync(store: store, api: ChangesDrop(fake, drop: 1, failure: .badRequest), masterKey: { key })

    let id = testID()
    try store.createNote(id: id, text: "typed", now: 1)

    #expect(await sync.syncNow() == .retrying("Notes couldn't sync. It will try again."))
    #expect(try #require(try store.note(id: id)).isDirty == false)
}
