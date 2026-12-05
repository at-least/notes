// Unit tests for the model over a store of its own and the server faked in
// process. The store refuses through a second connection to its file:
// triggers on each write, the notes table dropped for a read.
import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import SQLite3
import Testing

@testable import Notes_iOS

@MainActor
@Suite
struct AppModelTests {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("notes-model-tests-" + UUID().uuidString, isDirectory: true)
    private let keychain = MasterKeychain.app(tempStoreSuffix: ".tests." + UUID().uuidString)
    private let api: FakeServerAPI

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keychain = keychain
        api = FakeServerAPI(directory: directory, masterKey: { try keychain.masterKey() })
    }

    private struct NotReady: Error {}

    /// The model, set up and on the notes screen.
    private func launched(password: String = "pw") async throws -> AppModel {
        let model = try AppModel(api: api, storeDirectory: directory, keychain: keychain)
        await model.beginSetup(password: password)
        guard case .ready = model.phase else {
            Issue.record("setup did not reach the notes: \(model.actionError?.text ?? "no sentence")")
            throw NotReady()
        }
        return model
    }

    /// Creates a note with `text` through New Note and returns its id.
    private func noted(_ model: AppModel, _ text: String) throws -> String {
        model.newNote()
        let id = try #require(model.selectedNoteID, "New Note selected nothing")
        model.saveEdit(id: id, to: text)
        return id
    }

    /// Locks the selected note through the press, and waits the seal out.
    private func locked(_ model: AppModel, id: String) async throws {
        model.pressLock()
        try await waitUntil("the seal") { model.selectedNote?.isLocked == true && model.lockPress == nil }
    }

    /// The rows as the store holds them, read past the model's list: a write
    /// the model made without reloading shows here.
    private func storedRows() throws -> [Note] {
        try storeElsewhere().notes()
    }

    /// A second connection to the store's file: a write the model did not
    /// make, as a sync's pull lands one.
    private func storeElsewhere() throws -> LocalStore {
        try LocalStore(path: directory.appendingPathComponent("notes.sqlite"))
    }

    private func stored(_ id: String) throws -> Note? {
        try storedRows().first { $0.id == id }
    }

    private func waitUntil(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out waiting for \(what)")
    }

    // MARK: the store's refusals

    /// The store refuses every write to its notes: a trigger on each.
    private func refuseWrites() throws {
        for event in ["INSERT", "UPDATE", "DELETE"] {
            try exec("CREATE TRIGGER refuse_\(event) BEFORE \(event) ON notes BEGIN SELECT RAISE(ABORT, 'refused'); END")
        }
    }

    private func allowWrites() throws {
        try exec("DROP TRIGGER refuse_INSERT; DROP TRIGGER refuse_UPDATE; DROP TRIGGER refuse_DELETE")
    }

    private func keyringVersion() async throws -> Int? {
        guard case .present(let keyring) = try await api.getKeyring() else { return nil }
        return keyring.version
    }

    /// The test's own connection to the store's file.
    ///
    /// The sync writes the same file from its actor, so the connection waits
    /// for a lock as the store's does.
    private func connect() throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open(directory.appendingPathComponent("notes.sqlite").path, &db) == SQLITE_OK, let opened = db else {
            sqlite3_close(db)
            throw StoreRefused("the store's file did not open")
        }
        sqlite3_busy_timeout(opened, 5000)
        return opened
    }

    private func exec(_ sql: String) throws {
        let db = try connect()
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw StoreRefused(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// One integer read from the store's file, past every list: a tombstone
    /// is in none.
    private func scalar(_ sql: String) throws -> Int {
        let db = try connect()
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let prepared = statement else {
            throw StoreRefused(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(prepared) }
        guard sqlite3_step(prepared) == SQLITE_ROW else {
            throw StoreRefused("no row for \(sql)")
        }
        return Int(sqlite3_column_int64(prepared, 0))
    }

    /// The rows the store's file holds for `id`, tombstones included.
    private func rowCount(_ id: String) throws -> Int {
        try scalar("SELECT COUNT(*) FROM notes WHERE id = '\(id)'")
    }

    private func tombstoneCount(_ id: String) throws -> Int {
        try scalar("SELECT COUNT(*) FROM notes WHERE id = '\(id)' AND deleted = 1")
    }

    /// Rewrites the fake server's keyring, as another device's change of
    /// password would leave it.
    private func moveServerKeyring(to keyring: Data) throws {
        var state = try serverState()
        state["keyringBlob"] = keyring.base64EncodedString()
        state["keyringVersion"] = (state["keyringVersion"] as? Int ?? 0) + 1
        try JSONSerialization.data(withJSONObject: state).write(to: serverStateURL, options: .atomic)
    }

    private var serverStateURL: URL {
        directory.appendingPathComponent("fake-server.json")
    }

    private func serverState() throws -> [String: Any] {
        let data = try Data(contentsOf: serverStateURL)
        let json = try JSONSerialization.jsonObject(with: data)
        return try #require(json as? [String: Any], "the fake server's state")
    }

    /// The fake server's row for `id`, as another device would be served it.
    private func serverRow(_ id: String) throws -> [String: Any]? {
        let state = try serverState()
        let notes = try #require(state["notes"] as? [String: [String: Any]], "the fake server's notes")
        return notes[id]
    }

    private struct StoreRefused: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    @Test
    func aRefusedWriteKeepsTheTypingOnScreenAndSaysSoUnderTheNoteUntilAWriteLands() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "typed")
        try refuseWrites()

        model.saveEdit(id: id, to: "typed more")
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "typed more")
        #expect(model.storeFailure == .underNote(Message.couldNotEdit))
        #expect(try stored(id)?.text == "typed", "the refused write landed")

        try allowWrites()
        model.saveEdit(id: id, to: "typed more!")
        #expect(model.storeFailure == nil)
        #expect(try stored(id)?.text == "typed more!")

        // Leaving the note drops the typing and the sentence with it.
        model.saveEdit(id: id, to: "kept on screen")
        try refuseWrites()
        model.saveEdit(id: id, to: "kept on screen, refused")
        model.selectedNoteID = nil
        model.selectedNoteID = id
        #expect(model.storeFailure == nil)
        let again = try #require(model.selectedNote)
        #expect(model.editorText(for: again) == "kept on screen")
    }

    @Test
    func aRefusedCreateAndDeleteSaySoInTheAttentionLineAndLeaveTheList() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "one")
        try refuseWrites()

        model.newNote()
        #expect(model.storeFailure == .inList(Message.couldNotCreate))
        #expect(model.noteStoreFailure == nil)
        #expect(try storedRows().count == 1)

        model.delete(try #require(model.notes.first))
        #expect(model.storeFailure == .inList(Message.couldNotDelete))
        #expect(try stored(id) != nil, "the refused delete removed the row")
        #expect(model.undoOffer == nil)
    }

    @Test
    func aRefusedUndoKeepsTheOfferAndSaysSoInTheAttentionLine() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "one")
        model.delete(try #require(model.notes.first))
        try #require(model.undoOffer != nil)
        try refuseWrites()

        model.undoDelete()
        #expect(model.storeFailure == .inList(Message.couldNotUndo))
        #expect(model.undoOffer != nil, "the refused restore withdrew the offer")
        #expect(try stored(id) == nil, "the refused restore wrote the row")

        try allowWrites()
        model.undoDelete()
        #expect(model.undoOffer == nil)
        #expect(model.storeFailure == nil)
        #expect(try stored(id)?.text == "one")
    }

    @Test
    func aRefusedReadKeepsTheListAsItWasAndSaysSoUnderTheOpenNote() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        _ = try noted(model, "kept")
        try exec("DROP TABLE notes")

        await model.syncNow()
        #expect(model.storeFailure == .underNote(Message.couldNotRead))
        #expect(model.listStoreFailure == nil)
        #expect(model.notes.map(\.text) == ["kept"], "the refused read changed the list")

        // Each refusal names its act, byte for byte.
        #expect(Message.couldNotEdit.text == "Notes couldn't save this change. Your next change saves the note.")
        #expect(Message.couldNotCreate.text == "Notes couldn't create a note.")
        #expect(Message.couldNotDelete.text == "Notes couldn't delete the note.")
        #expect(Message.couldNotUndo.text == "Notes couldn't undo the delete.")
        #expect(Message.couldNotRead.text == "Notes couldn't load your notes. It will try again.")
    }

    @Test
    func aRefusedReadWithNoNoteOpenSaysSoInTheAttentionLine() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        _ = try noted(model, "kept")
        model.selectedNoteID = nil
        try exec("DROP TABLE notes")

        await model.syncNow()
        #expect(model.storeFailure == .inList(Message.couldNotRead))
        #expect(model.noteStoreFailure == nil)
    }

    /// The sentences the notes screen hears from the sync are the ones the
    /// unlock screen and the forms show: one per state.
    @Test
    func theKeychainAndTheDamagedRecordSentencesAreTheSameOnEveryScreen() async throws {
        defer { keychain.delete() }
        let path = directory.appendingPathComponent("notes.sqlite")
        let unreadable = Sync(
            store: try LocalStore(path: path), api: api, masterKey: { throw KeychainReadFailure.keychainUnreadable })
        guard case .failed(let keychainSentence) = await unreadable.syncNow() else {
            Issue.record("a Keychain read that fails did not fail the sync")
            return
        }
        #expect(keychainSentence == Message.unlockKeychainUnreadable.text)

        _ = try await launched()
        try moveServerKeyring(to: Data("AAAA".utf8))
        let keychain = keychain
        let damaged = Sync(store: try LocalStore(path: path), api: api, masterKey: { try keychain.masterKey() })
        guard case .failed(let recordSentence) = await damaged.syncNow() else {
            Issue.record("a keyring that does not parse did not fail the sync")
            return
        }
        #expect(recordSentence == Message.keyringUnusable.text)
    }

    // MARK: the lock

    @Test
    func aRelockOfAnOpenCopyWritesNothing() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id) == .opened)
        model.saveEdit(id: id, to: "edited")
        let edited = try #require(try stored(id))

        model.pressLock()
        #expect(!model.isOpen(id))
        #expect(model.lockedDetail == LockedDetail(noteID: id, justSealed: true))
        let after = try #require(try stored(id))
        #expect(after.updatedAt == edited.updatedAt, "the relock stamped the row")
        #expect(after.blob == edited.blob, "the relock wrote a blob")
    }

    /// The lock makes its key before the text is taken, and the store seals
    /// the text it holds when the seal runs.
    ///
    /// Edits keep landing from a second connection until the row is sealed,
    /// so the last one that landed fell inside the lock's KDFs.
    @Test
    func anotherDevicesEditThatLandsWhileTheLockIsWorkingIsTheTextThatIsSealed() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let elsewhere = try storeElsewhere()

        model.pressLock()
        var landed = "secret"
        for edit in 1...2_000 {
            let text = "edited elsewhere \(edit)"
            guard try elsewhere.setText(id: id, text: text, now: nowMs()) else { break }
            landed = text
            try await Task.sleep(for: .milliseconds(5))
        }
        try await waitUntil("the press's end") { model.lockPress == nil }
        let blob = try #require(try stored(id)?.blob, "the lock sealed nothing")
        #expect(try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw").text == landed)
    }

    /// The server's keyring moves to another master key under the same
    /// password, so the lock's own check of the password passes whichever
    /// keyring it reads: only the stale key stands between it and the seal.
    @Test
    func aLockStillWorkingWhenTheKeyIsFoundStaleSealsNothing() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try moveServerKeyring(to: NotesCrypto.makeKeyring(masterKey: NotesCrypto.generateMasterKey(), password: "pw"))

        model.pressLock()
        await model.syncNow()
        guard case .unlock = model.phase else {
            Issue.record("the stale key did not bring the unlock screen up")
            return
        }
        try #require(model.lockPress?.working == true, "the lock ended before the key was found stale")
        try await waitUntil("the press's end") { model.lockPress == nil }
        #expect(try stored(id)?.text == "secret", "a lock that outlived its session sealed the note")
        #expect(!model.hasVerifiedPassword, "a lock that outlived its session cached its password")
    }

    @Test
    func aKeystrokeOnANoteLockedMeanwhileWritesNothingAndTheBlobStands() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let blob = try NotesCrypto.makeLockedNote("secret", id: id, password: "pw").blob
        try #require(try storeElsewhere().sealPlainNote(id: id, now: 1) { _ in blob })

        model.saveEdit(id: id, to: "secret, typed over the lock")
        let row = try #require(try stored(id))
        #expect(row.blob == blob)
        #expect(row.text == nil)
        #expect(model.storeFailure == nil)
        #expect(model.selectedNote?.isLocked == true, "the screen still shows the note as plain")
    }

    // MARK: a change of password

    @Test
    func aLockedNoteThatDoesNotOpenUnderTheCurrentPasswordIsLeftAndNamedAndTheChangeGoesThrough() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let stubborn = try noted(model, "sealed elsewhere")
        let sealedElsewhere = try NotesCrypto.makeLockedNote(
            "sealed elsewhere", id: stubborn, password: "another password 12"
        ).blob
        try #require(try storeElsewhere().sealPlainNote(id: stubborn, now: 1) { _ in sealedElsewhere })
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let left = try #require(try stored(stubborn))

        #expect(await model.changePassword(current: "pw", new: "pw2") == false)
        #expect(model.changeFailure == Message.changedLeftNotes([left.updatedAt]))
        guard case .present(let keyring) = try await api.getKeyring() else {
            Issue.record("the server holds no keyring")
            return
        }
        #expect(keyring.version == 2, "the note that does not open stopped the change")
        _ = try NotesCrypto.unwrapKeyring(keyring.blob, password: "pw2")
        #expect(model.hasVerifiedPassword)
        #expect(!model.hasPendingCommit)
        #expect(try stored(stubborn)?.blob == sealedElsewhere, "the note that does not open was written")
        let moved = try #require(try stored(id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(moved, id: id, password: "pw2").text == "secret")
    }

    @Test
    func theKeyringGoesUpBeforeTheCommitAndARefusedCommitIsRetriedByTheSameButton() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealedUnderOld = try #require(try stored(id)?.blob)
        try refuseWrites()

        // The session holds the password setup verified; the change still stands on the typed one.
        #expect(await model.changePassword(current: "pw", new: "pw2") == false)
        // The server is on the new password; this device's row is not.
        #expect(try await keyringVersion() == 2)
        #expect(try stored(id)?.blob == sealedUnderOld, "the refused commit landed")
        #expect(model.changeFailure == Message.changeNotFinished)
        #expect(model.hasPendingCommit)

        try allowWrites()
        #expect(await model.changePassword(current: "anything", new: "anything"))
        #expect(!model.hasPendingCommit)
        #expect(model.changeFailure == nil)
        #expect(try await keyringVersion() == 2, "the retry sent the keyring again")
        let blob = try #require(try stored(id)?.blob)
        #expect(blob != sealedUnderOld)
        #expect(throws: (any Error).self) { try NotesCrypto.unlockLockedNote(sealedUnderOld, id: id, password: "pw2") }
        _ = try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw2")
    }

    /// A typo in the form's current password refuses the typed password
    /// alone: the session's verified one is still the right one, so Lock and
    /// the locked notes go on without asking for it again.
    @Test
    func aWrongTypedCurrentPasswordKeepsTheSessionsVerifiedPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        try #require(model.hasVerifiedPassword)

        #expect(await model.changePassword(current: "not it", new: "pw2") == false)
        #expect(model.changeFailure == Message.wrongPassword)
        #expect(
            model.hasVerifiedPassword,
            "a typo in Change Password's current field dropped the session's verified password, which is still right")
        #expect(try await keyringVersion() == 1, "a wrong current password sent the keyring")
    }

    /// The session's verified password is not the form's source: the typed
    /// current one is checked, and a wrong one is the typed password's own
    /// sentence.
    @Test
    func aChangeStandsOnTheTypedCurrentPasswordNeverTheSessionsCachedOne() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        try #require(model.hasVerifiedPassword)

        #expect(await model.changePassword(current: "not it", new: "pw2") == false)
        #expect(model.changeFailure == Message.wrongPassword)
        #expect(try await keyringVersion() == 1, "a wrong current password sent the keyring")

        #expect(await model.changePassword(current: "pw", new: "pw2"))
        #expect(model.changeFailure == nil)
        #expect(try await keyringVersion() == 2)
        #expect(model.hasVerifiedPassword)
    }

    // MARK: an empty note left

    @Test
    func anEmptyNoteLeftBeforeItsFirstUploadIsGone() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        model.newNote()
        let id = try #require(model.selectedNoteID, "New Note selected nothing")

        model.selectedNoteID = nil
        #expect(try stored(id) == nil, "the empty note's row stayed")
        #expect(model.notes.isEmpty)
        await model.syncNow()
        #expect(model.status == .idle)
        #expect(try stored(id) == nil)
    }

    @Test
    func anEmptyNoteLeftAfterItsUploadBecomesATombstoneTheSyncPushes() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        model.newNote()
        let id = try #require(model.selectedNoteID, "New Note selected nothing")
        model.saveEdit(id: id, to: "typed")
        await model.syncNow()
        model.saveEdit(id: id, to: "")
        await model.syncNow()
        let uploaded = try #require(try stored(id))
        #expect(!uploaded.isDirty, "the empty note never finished its upload")

        model.selectedNoteID = nil
        #expect(try tombstoneCount(id) == 1, "the uploaded empty note left no tombstone")
        #expect(model.notes.isEmpty)

        await model.syncNow()
        #expect(try rowCount(id) == 0, "the tombstone's delete was never pushed")
    }

    @Test
    func aNoteWithTextStaysWhenItIsLeft() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "kept")

        model.selectedNoteID = nil
        #expect(try stored(id)?.text == "kept")
        #expect(model.notes.map(\.id) == [id])
    }

    /// A process can end with an empty note open; the next launch finds
    /// every one of them left, and so discards them.
    @Test
    func theLaunchDiscardsEveryEmptyNote() async throws {
        defer { keychain.delete() }
        let neverUploaded = UUID().uuidString.lowercased()
        try LocalStore(path: directory.appendingPathComponent("notes.sqlite")).createNote(id: neverUploaded, text: "", now: 1)
        let model = try await launched()
        #expect(try stored(neverUploaded) == nil, "the launch kept an empty note that was left")
        #expect(try serverRow(neverUploaded) == nil, "something was sent for a note that was never uploaded")

        // An uploaded one too, left by a process that ended on it, beside a
        // note with text that stays.
        let kept = try noted(model, "kept")
        model.newNote()
        let uploaded = try #require(model.selectedNoteID, "New Note selected nothing")
        model.saveEdit(id: uploaded, to: "typed")
        await model.syncNow()
        model.saveEdit(id: uploaded, to: "")
        await model.syncNow()
        let relaunched = try AppModel(api: api, storeDirectory: directory, keychain: keychain)
        await relaunched.start()
        guard case .ready = relaunched.phase else {
            Issue.record("the relaunch did not reach the notes")
            return
        }
        // The launch's own sync has pushed the tombstone by the time start
        // returns, so the server's delete is what is left to see.
        #expect(relaunched.notes.map(\.id) == [kept])
        #expect(try rowCount(uploaded) == 0, "the launch's tombstone was never pushed")
        #expect(try serverRow(uploaded)?["deleted"] as? Bool == true, "the launch sent no delete for the uploaded empty note")
    }

    /// Every empty note is discarded as it is left, so no other row is left
    /// to reuse: a second press on the open empty one creates nothing and
    /// asks for its focus.
    @Test
    func aNewNotePressOnTheEmptyNoteThatIsOpenCreatesNothing() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        model.newNote()
        let id = try #require(model.selectedNoteID, "New Note selected nothing")

        model.newNote()
        #expect(model.selectedNoteID == id)
        #expect(model.pendingAutofocusID == id)
        #expect(try storedRows().count == 1)
    }

    // MARK: the session's password, refused

    /// A blob refusing the session's password says it changed on another
    /// device.
    ///
    /// The session's verified password opens the selected sealed note; a
    /// blob that refuses it was sealed under another password. Nobody typed
    /// anything, so the sentence names the change, not a mistake.
    @Test
    func aBlobRefusingTheSessionsPasswordSaysItChangedOnAnotherDevice() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealed = try #require(try stored(id)?.blob)
        let (elsewhere, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "another password 12")
        _ = try LocalStore(path: directory.appendingPathComponent("notes.sqlite")).replaceLockedBlobs(
            [BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1)

        // Leaving and returning stands the no-prompt open up.
        model.selectedNoteID = nil
        model.selectedNoteID = id
        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }
        #expect(model.lockedDetail?.failure == Message.changedElsewhere)
        #expect(!model.hasVerifiedPassword, "the refused password stayed cached")
        #expect(!model.isOpen(id))
    }

    /// A keyring refusing the session's password says it changed on another
    /// device.
    ///
    /// The session's verified password seals without a sheet; a keyring that
    /// refuses it means another device changed the password. The cache goes,
    /// the next press is the sheet's, and there a typed password is a typing
    /// mistake like any other.
    @Test
    func aKeyringRefusingTheSessionsPasswordSaysItChangedOnAnotherDevice() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let masterKey = try #require(try keychain.masterKey())
        try moveServerKeyring(to: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))

        model.pressLock()
        try await waitUntil("the lock sheet") { model.lockSheet != nil }
        #expect(model.lockSheet?.failure == Message.changedElsewhere)
        #expect(model.lockPress == nil, "the refusal was said where no field is")
        #expect(!model.hasVerifiedPassword, "the refused password stayed cached")
        #expect(try stored(id)?.isLocked == false, "a refused password sealed the note")

        await model.submitLockSheet(password: "pw")
        #expect(model.lockSheet?.failure == Message.wrongPassword)
    }

    // MARK: setup

    @Test
    func aOneCharacterPasswordSetsUp() async throws {
        defer { keychain.delete() }
        _ = try await launched(password: "a")
    }

    // MARK: the sentences

    /// One sentence per state, the same on every screen: these are pinned
    /// byte for byte beside sync's own two.
    @Test
    func theScreensSentencesAreByteExact() {
        let keyringSentence =
            "The server's password record is damaged. "
            + "Notes can't sync, lock, unlock or change a password until it is repaired."
        #expect(Message.keyringUnusable.text == keyringSentence)
        #expect(
            Message.unlockKeychainUnreadable.text == "Notes can't read its key in the Keychain. Unlock the device and try again.")
        #expect(Message.noConnectionScreen.text == "Connect to your tailnet. Notes will keep trying.")
        let cantOpen =
            "Notes can't open its notes on this device. Restart the device, then try again. "
            + "Notes that finished syncing are safe on the server."
        #expect(Message.cantOpenNotesDetail.text == cantOpen)
        #expect(Message.couldNotSetUp.text == "Notes couldn't set your password. Try again.")
        let noKeyring = " The server has no password set up. Notes will ask you to set one on its next sync."
        #expect(Message.noKeyringToChangePassword.text == "Notes can't change the password." + noKeyring)
        #expect(Message.noKeyringToLock.text == "Notes can't lock the note." + noKeyring)
    }
}
