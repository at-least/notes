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
    /// The model's way to `api`: a test drops it to fail a keyring request.
    private let line: Line

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keychain = keychain
        api = FakeServerAPI(directory: directory, masterKey: { try keychain.masterKey() })
        line = Line(to: api)
    }

    private struct NotReady: Error {}

    /// The model, set up and on the notes screen.
    private func launched(password: String = "pw") async throws -> AppModel {
        let model = try AppModel(api: line, storeDirectory: directory, keychain: keychain)
        await model.beginSetup(password: password)
        guard case .ready = model.phase else {
            Issue.record("setup did not reach the notes: \(model.actionError?.text ?? "no sentence")")
            throw NotReady()
        }
        return model
    }

    /// A later launch over the same store and Keychain item: on the notes
    /// screen, its session holding no verified password.
    private func relaunched() async throws -> AppModel {
        let model = try AppModel(api: line, storeDirectory: directory, keychain: keychain)
        await model.start()
        guard case .ready = model.phase else {
            Issue.record("the relaunch did not reach the notes, but \(screen(model))")
            throw NotReady()
        }
        return model
    }

    /// Another device on the same server, not launched.
    ///
    /// Its store and its Keychain item are its own; the caller deletes the
    /// item.
    private func device(_ name: String) throws -> (model: AppModel, keychain: MasterKeychain) {
        let keychain = MasterKeychain.app(tempStoreSuffix: ".tests." + UUID().uuidString)
        let model = try AppModel(api: line, storeDirectory: directory.appendingPathComponent(name), keychain: keychain)
        return (model, keychain)
    }

    /// The screen the model is on, by name: a Phase does not compare.
    private func screen(_ model: AppModel) -> String {
        switch model.phase {
        case .checking: "checking"
        case .noConnection: "noConnection"
        case .setup: "setup"
        case .unlock: "unlock"
        case .ready: "ready"
        }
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

    private struct TimedOut: Error, CustomStringConvertible {
        let description: String
    }

    /// Waits for `condition`; a wait that runs out throws, so the test stops
    /// at the wait and says which one.
    private func waitUntil(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TimedOut(description: "timed out waiting for \(what)")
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

    /// Takes the fake server's keyring away, as a wiped server holds none.
    private func wipeServerKeyring() throws {
        var state = try serverState()
        state["keyringBlob"] = nil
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
        let saved = try #require(model.selectedNote)
        #expect(model.editorText(for: saved) == "typed more!", "the refused typing is shown over the write that landed")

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
        #expect(model.lockedDetail == LockedDetail(noteID: id, justSealed: false))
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

    // MARK: the lock's sheet and its failures

    @Test
    func aLockPressWithNoVerifiedPasswordOpensTheSheetAndItsSealAdmitsTheTypedPassword() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.selectedNoteID = id
        try #require(!model.hasVerifiedPassword)

        model.pressLock()
        #expect(model.lockSheet == LockSheet(noteID: id))
        #expect(model.lockPress == nil, "a press with no password to seal with started a seal")

        await model.submitLockSheet(password: "pw")
        #expect(model.lockSheet == nil, "the sheet stayed up over the note it sealed")
        #expect(try stored(id)?.isLocked == true)
        #expect(model.lockedDetail == LockedDetail(noteID: id, justSealed: true))
        #expect(model.hasVerifiedPassword, "the password the keyring verified was not kept for the session")
    }

    @Test
    func aSheetThatRefusedATypoTakesTheNextSubmit() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.selectedNoteID = id
        model.pressLock()

        await model.submitLockSheet(password: "typo")
        #expect(model.lockSheet == LockSheet(noteID: id, working: false, failure: .wrongPassword))
        #expect(try stored(id)?.isLocked == false, "a typo sealed the note")

        await model.submitLockSheet(password: "pw")
        #expect(model.lockSheet == nil, "the sheet did not take the submit after a typo")
        #expect(try stored(id)?.isLocked == true)
    }

    /// The seal's Task lands after the selection moved: the just-sealed
    /// detail is the sealed note's own, never stood up under another
    /// selection.
    @Test
    func aSealThatEndsAfterTheSelectionMovedStandsNoDetailUp() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")

        model.pressLock()
        model.selectedNoteID = nil
        try await waitUntil("the press's end") { model.lockPress == nil }
        #expect(try stored(id)?.isLocked == true)
        #expect(model.lockedDetail == nil, "a detail stands for a note that is not the selection")
    }

    /// The sheet is the answer only where its note is on screen: with the
    /// selection moved, the refusal stays on the press, shown when its note
    /// is selected again.
    @Test
    func aSessionPasswordRefusedAfterTheSelectionMovedIsSaidOnThePressAndOpensNoSheet() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let masterKey = try #require(try keychain.masterKey())
        try moveServerKeyring(to: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))

        model.pressLock()
        model.selectedNoteID = nil
        try await waitUntil("the press's end") { model.lockPress?.working != true }
        #expect(model.lockPress == LockPress(noteID: id, working: false, failure: .changedElsewhere))
        #expect(model.lockSheet == nil, "a sheet opened over a note that is not on screen")
    }

    @Test
    func aLockPressWithNoKeyringOnTheServerSaysSoOnThePressAndKeepsThePassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try wipeServerKeyring()

        model.pressLock()
        try await waitUntil("the press's end") { model.lockPress?.working != true }
        #expect(model.lockPress == LockPress(noteID: id, working: false, failure: .noKeyringToLock))
        #expect(model.lockSheet == nil)
        #expect(try stored(id)?.isLocked == false, "a lock no keyring verified sealed the note")
        #expect(model.hasVerifiedPassword, "a missing keyring dropped a password nothing refused")
    }

    @Test
    func aLockPressAgainstADamagedKeyringSaysSoOnThePressAndKeepsThePassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try moveServerKeyring(to: Data("AAAA".utf8))

        model.pressLock()
        try await waitUntil("the press's end") { model.lockPress?.working != true }
        #expect(model.lockPress == LockPress(noteID: id, working: false, failure: .keyringUnusable))
        #expect(try stored(id)?.isLocked == false, "a lock no keyring verified sealed the note")
        #expect(model.hasVerifiedPassword, "a keyring that does not parse dropped a password it never checked")
    }

    @Test
    func aLockPressWithTheServerOutOfReachSaysToConnectAndKeepsThePassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        await line.set(.keyringReadsFail)

        model.pressLock()
        try await waitUntil("the press's end") { model.lockPress?.working != true }
        #expect(model.lockPress == LockPress(noteID: id, working: false, failure: .noConnectionToLock))
        #expect(try stored(id)?.isLocked == false, "a lock no keyring verified sealed the note")
        #expect(model.hasVerifiedPassword, "a lost connection dropped a password nothing refused")
    }

    @Test
    func lockIsOfferedForAPlainNoteAndAnOpenCopyAndNeverForASealedOneOrDuringASeal() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        #expect(!model.lockNoteEnabled, "Lock is offered with no note selected")
        let id = try noted(model, "secret")
        #expect(model.lockNoteEnabled, "Lock is not offered for a plain note")

        model.pressLock()
        #expect(!model.lockNoteEnabled, "Lock is offered while a seal is in flight")
        try await waitUntil("the seal") { model.selectedNote?.isLocked == true && model.lockPress == nil }
        #expect(!model.lockNoteEnabled, "Lock is offered for a sealed note with no copy open")

        #expect(await model.openLockedNote(id: id) == .opened)
        #expect(model.lockNoteEnabled, "Lock is not offered for an open copy")
    }

    // MARK: an open copy

    @Test
    func anOpenCopysEditsAreSealedIntoItsBlobOneAfterAnother() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id) == .opened)
        #expect(model.lockedDetail == nil, "the locked detail stands over the note it opened")

        model.saveEdit(id: id, to: "one")
        model.saveEdit(id: id, to: "two")
        #expect(model.isOpen(id), "an edit of the open copy closed it")
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "two")
        let row = try #require(try stored(id))
        #expect(row.text == nil, "an open copy's edit was stored as text")
        let blob = try #require(row.blob, "the open copy's edit left no blob")
        #expect(try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw").text == "two")
    }

    /// The copy's key seals only into the blob the copy was opened from: a
    /// blob another device wrote holds another key.
    @Test
    func anEditOfACopyWhoseBlobWasReplacedIsDroppedAndTheNoteShowsLockedAgain() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id) == .opened)
        let sealed = try #require(try stored(id)?.blob)
        let elsewhere = try NotesCrypto.makeLockedNote("from elsewhere", id: id, password: "pw").blob
        #expect(
            try storeElsewhere().replaceLockedBlobs([BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1) == [id])

        model.saveEdit(id: id, to: "typed over it")
        #expect(!model.isOpen(id), "the copy stayed open over a blob it was not opened from")
        #expect(try stored(id)?.blob == elsewhere, "the edit was written over the other device's blob")
        #expect(model.lockedDetail == LockedDetail(noteID: id, justSealed: false))
    }

    @Test
    func aSyncClosesACopyWhoseBlobWasReplacedAndKeepsOneTheStoreStillBacks() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let replaced = try noted(model, "replaced")
        try await locked(model, id: replaced)
        #expect(await model.openLockedNote(id: replaced) == .opened)
        let kept = try noted(model, "kept")
        try await locked(model, id: kept)
        #expect(await model.openLockedNote(id: kept) == .opened)
        let sealed = try #require(try stored(replaced)?.blob)
        let elsewhere = try NotesCrypto.makeLockedNote("from elsewhere", id: replaced, password: "pw").blob
        _ = try storeElsewhere().replaceLockedBlobs([BlobChange(id: replaced, expected: sealed, blob: elsewhere)], now: 1)

        await model.syncNow()
        #expect(!model.isOpen(replaced), "the copy stayed open over a blob it was not opened from")
        #expect(model.isOpen(kept), "the sync closed a copy the store still backs")
    }

    @Test
    func aSyncThatFindsTheOpenNoteSealedOpensItWithTheSessionsPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let blob = try NotesCrypto.makeLockedNote("sealed elsewhere", id: id, password: "pw").blob
        try #require(try storeElsewhere().sealPlainNote(id: id, now: 1) { _ in blob })

        await model.syncNow()
        try await waitUntil("the sealed note's open") { model.isOpen(id) }
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "sealed elsewhere")
    }

    @Test
    func aSyncLeavesTheJustSealedDetailAsItStands() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        try #require(model.lockedDetail == LockedDetail(noteID: id, justSealed: true))

        await model.syncNow()
        #expect(model.lockedDetail == LockedDetail(noteID: id, justSealed: true))
        #expect(!model.isOpen(id), "a sync opened the note this session just sealed")
    }

    // MARK: the unlock prompt

    @Test
    func aTypoAtTheUnlockPromptIsSaidThereAndTheRightPasswordOpensTheNoteAndIsKept() async throws {
        defer { keychain.delete() }
        let first = try await launched()
        let id = try noted(first, "secret")
        try await locked(first, id: id)
        let model = try await relaunched()
        model.selectedNoteID = id
        try #require(model.lockedDetail == LockedDetail(noteID: id, justSealed: false))

        #expect(await model.openLockedNote(id: id, password: "typo") == .failed(.wrongPassword))
        #expect(model.lockedDetail == LockedDetail(noteID: id, justSealed: false, working: false, failure: .wrongPassword))
        #expect(!model.isOpen(id))
        #expect(!model.hasVerifiedPassword, "a refused password was kept for the session")

        #expect(await model.openLockedNote(id: id, password: "pw") == .opened)
        #expect(model.lockedDetail == nil, "the prompt stands over the note it opened")
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "secret")
        #expect(model.hasVerifiedPassword, "the password that opened the note was not kept for the session")
    }

    // MARK: the stale key

    /// Everything that was the session's goes with the key: the copy, the
    /// sheet, the undo offer, the list and the selection.
    @Test
    func aStaleKeyTakesTheSessionDownToTheUnlockScreen() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let opened = try noted(model, "secret")
        try await locked(model, id: opened)
        #expect(await model.openLockedNote(id: opened) == .opened)
        let deleted = try noted(model, "deleted")
        _ = try noted(model, "plain")
        // The session's password, refused by the keyring, is what puts the sheet up.
        let masterKey = try #require(try keychain.masterKey())
        try moveServerKeyring(to: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))
        model.pressLock()
        try await waitUntil("the lock sheet") { model.lockSheet != nil }
        model.delete(try #require(model.notes.first(where: { $0.id == deleted })))
        try #require(model.undoOffer != nil)
        try #require(model.isOpen(opened))
        try moveServerKeyring(to: NotesCrypto.makeKeyring(masterKey: NotesCrypto.generateMasterKey(), password: "pw"))

        await model.syncNow()
        try await waitUntil("the unlock screen") { screen(model) == "unlock" }
        #expect(model.unlockPrompt == .changedElsewhere)
        #expect(keychain.read() == .notFound, "the stale key stayed in the Keychain")
        #expect(!model.isOpen(opened), "a copy outlived the session")
        #expect(model.lockSheet == nil, "the lock sheet outlived the session")
        #expect(model.undoOffer == nil, "the undo offer outlived the session")
        #expect(model.notes.isEmpty, "the list outlived the session")
        #expect(model.selectedNoteID == nil, "the selection outlived the session")
        #expect(!model.hasVerifiedPassword)
    }

    @Test
    func aStaleKeyDropsTheKeptCommit() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        try refuseWrites()
        #expect(await model.changePassword(current: "pw", new: "pw2") == false)
        try #require(model.hasPendingCommit)
        try allowWrites()
        try moveServerKeyring(to: NotesCrypto.makeKeyring(masterKey: NotesCrypto.generateMasterKey(), password: "pw3"))

        await model.syncNow()
        try await waitUntil("the unlock screen") { screen(model) == "unlock" }
        #expect(!model.hasPendingCommit, "a commit of the old session is kept for the next one's button")
    }

    // MARK: a change of password, the keyring's answers

    @Test
    func aChangeWithNoKeyringOnTheServerSaysSoAndKeepsThePassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        try wipeServerKeyring()

        #expect(await model.changePassword(current: "pw", new: "pw2") == false)
        #expect(model.changeFailure == .noKeyringToChangePassword)
        #expect(model.hasVerifiedPassword, "a missing keyring dropped a password nothing refused")
    }

    /// Another device's change lands between this one's read and its PUT:
    /// the PUT is refused, nothing is committed, and the session's password
    /// may be the one that device replaced.
    @Test
    func aChangeAnotherDeviceBeatCommitsNothingAndDropsTheSessionsPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealed = try #require(try stored(id)?.blob)
        let masterKey = try #require(try keychain.masterKey())
        let theirs = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12")
        await line.beforeNextKeyringPut { try await moveServerKeyring(to: theirs) }

        #expect(await model.changePassword(current: "pw", new: "pw2") == false)
        #expect(model.changeFailure == .changedElsewhere)
        #expect(!model.hasVerifiedPassword, "the password another device replaced stayed cached")
        #expect(!model.hasPendingCommit)
        #expect(try stored(id)?.blob == sealed, "a refused change re-wrapped the note")
    }

    @Test
    func aChangeWhosePutLandedAndWhoseAnswerWasLostIsCommitted() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        await line.set(.keyringPutAnswerIsLost)

        #expect(await model.changePassword(current: "pw", new: "pw2"))
        #expect(model.changeFailure == nil)
        #expect(try await keyringVersion() == 2)
        let blob = try #require(try stored(id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw2").text == "secret")
    }

    @Test
    func aChangeWhosePutNeverArrivedSaysToConnectAndLeavesTheOldPasswordEverywhere() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealed = try #require(try stored(id)?.blob)
        await line.set(.keyringPutNeverArrives)

        #expect(await model.changePassword(current: "pw", new: "pw2") == false)
        #expect(model.changeFailure == .noConnection)
        #expect(try await keyringVersion() == 1)
        #expect(try stored(id)?.blob == sealed, "a change the server never took re-wrapped the note")
        #expect(!model.hasPendingCommit)
        #expect(model.hasVerifiedPassword, "a lost connection dropped a password nothing refused")
    }

    @Test
    func aCopyOpenAcrossAChangeGoesOnTakingEditsUnderTheNewPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id) == .opened)

        #expect(await model.changePassword(current: "pw", new: "pw2"))
        model.saveEdit(id: id, to: "edited after the change")
        #expect(model.isOpen(id), "the first edit after the change closed the copy")
        let blob = try #require(try stored(id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw2").text == "edited after the change")
    }

    @Test
    func afterAChangeALockPressSealsUnderTheNewPasswordWithNoSheet() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        #expect(await model.changePassword(current: "pw", new: "pw2"))

        model.pressLock()
        try await waitUntil("the press's end") { model.lockPress == nil }
        #expect(model.lockSheet == nil, "the session went on holding the old password")
        let blob = try #require(try stored(id)?.blob, "the press sealed nothing")
        #expect(try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw2").text == "secret")
    }

    /// The keyring is on the new password from the PUT on, whatever the
    /// commit did: the session's password moves with it.
    @Test
    func afterARefusedCommitALockPressSealsUnderTheNewPasswordWithNoSheet() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let sealedBefore = try noted(model, "sealed before")
        try await locked(model, id: sealedBefore)
        let id = try noted(model, "secret")
        try refuseWrites()
        #expect(await model.changePassword(current: "pw", new: "pw2") == false)
        try #require(model.changeFailure == .changeNotFinished)
        try allowWrites()

        model.pressLock()
        try await waitUntil("the press's end") { model.lockPress == nil }
        #expect(model.lockSheet == nil, "the session went on holding the old password")
        let blob = try #require(try stored(id)?.blob, "the press sealed nothing")
        #expect(try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw2").text == "secret")
    }

    /// A note another device sealed under the old password lands between
    /// the change's read and its commit: the settle moves it too.
    @Test
    func aNoteSealedUnderTheOldPasswordThatArrivesDuringAChangeIsMovedToTheNewOne() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let arriving = try noted(model, "arrives sealed")
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealedElsewhere = try NotesCrypto.makeLockedNote("arrives sealed", id: arriving, password: "pw").blob
        let elsewhere = try storeElsewhere()
        await line.beforeNextKeyringPut {
            _ = try elsewhere.sealPlainNote(id: arriving, now: 1) { _ in sealedElsewhere }
        }

        #expect(await model.changePassword(current: "pw", new: "pw2"))
        #expect(model.changeFailure == nil)
        let moved = try #require(try stored(arriving)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(moved, id: arriving, password: "pw2").text == "arrives sealed")
    }

    // MARK: delete and undo

    @Test
    func deletingTheOpenNoteClearsTheSelectionAndItsUndoGivesItBack() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "one")

        model.delete(try #require(model.selectedNote))
        #expect(model.selectedNoteID == nil, "the deleted note is still the selection")
        #expect(model.notes.isEmpty)

        model.undoDelete()
        #expect(model.selectedNoteID == id, "the undo did not give the selection back")
        #expect(model.notes.map(\.id) == [id])
    }

    @Test
    func deletingAnotherNoteLeavesTheSelectionAndItsUndoMovesNone() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let other = try noted(model, "other")
        let open = try noted(model, "open")

        model.delete(try #require(model.notes.first(where: { $0.id == other })))
        #expect(model.selectedNoteID == open, "a delete of another note moved the selection")

        model.selectedNoteID = nil
        model.undoDelete()
        #expect(model.selectedNoteID == nil, "the undo selected a note whose delete had cleared no selection")
        #expect(Set(model.notes.map(\.id)) == [other, open])
    }

    @Test
    func theUndoOfferEndsFiveSecondsAfterItsDelete() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        _ = try noted(model, "one")
        model.delete(try #require(model.selectedNote))
        let offered = ContinuousClock.now
        try #require(model.undoOffer != nil)

        try await waitUntil("the offer's end") { model.undoOffer == nil }
        let stood = ContinuousClock.now - offered
        #expect(stood >= .seconds(4.5), "the offer stood \(stood)")
    }

    // MARK: New Note and the search

    @Test
    func aNewNoteAsksForTheFocusUntilItIsLeft() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "one")
        #expect(model.pendingAutofocusID == id, "New Note asked for no focus on the note it created")

        model.selectedNoteID = nil
        #expect(model.pendingAutofocusID == nil, "the focus request outlived its note's selection")
    }

    @Test
    func newNoteClearsTheSearchAndReturnsFromThePreviewToTheEditor() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        model.searchQuery = "one"
        model.showsPreview = true

        model.newNote()
        #expect(model.searchQuery == "", "the search would filter the new note out")
        #expect(!model.showsPreview, "the new note opened in the preview")
    }

    @Test
    func theSearchMatchesTextWhateverItsCaseAndNeverALockedNoteEvenOpen() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let matching = try noted(model, "Groceries for Friday")
        let other = try noted(model, "something else")
        let sealed = try noted(model, "groceries, sealed")
        try await locked(model, id: sealed)
        #expect(await model.openLockedNote(id: sealed) == .opened)

        model.searchQuery = "groceries"
        #expect(model.visibleNotes.map(\.id) == [matching])
        model.searchQuery = ""
        #expect(Set(model.visibleNotes.map(\.id)) == [matching, other, sealed])
    }

    // MARK: the launch's routes

    @Test
    func aSecondDeviceUnlocksWithTheFirstsPasswordAndKeepsItsKey() async throws {
        defer { keychain.delete() }
        _ = try await launched()
        let second = try device("second")
        defer { second.keychain.delete() }

        await second.model.start()
        #expect(screen(second.model) == "unlock")
        #expect(second.model.unlockPrompt == .unlockFirstDevicePrompt)

        // A sync is the notes screen's: here it would read "no key" as a stale one.
        await second.model.syncNow()
        #expect(screen(second.model) == "unlock")
        #expect(second.model.unlockPrompt == .unlockFirstDevicePrompt, "a sync on the unlock screen changed its prompt")

        await second.model.unlock(with: "typo")
        #expect(second.model.actionError == .wrongPassword)
        #expect(screen(second.model) == "unlock")
        #expect(!second.model.hasVerifiedPassword, "a refused password was kept for the session")

        await second.model.unlock(with: "pw")
        #expect(screen(second.model) == "ready")
        #expect(second.model.actionError == nil)
        #expect(second.model.hasVerifiedPassword, "the password the keyring verified was not kept for the session")
        #expect(second.keychain.read() == keychain.read(), "the second device does not hold the first one's key")
    }

    @Test
    func aDeviceWithNoKeyAndNoKeyringOnTheServerSetsUp() async throws {
        let model = try AppModel(api: line, storeDirectory: directory, keychain: keychain)
        await model.start()
        #expect(screen(model) == "setup")
    }

    @Test
    func aLaunchThatCannotReachTheServerSaysSoUntilARecheckDoes() async throws {
        await line.set(.keyringReadsFail)
        let model = try AppModel(api: line, storeDirectory: directory, keychain: keychain)
        await model.start()
        #expect(screen(model) == "noConnection")

        await model.retryConnection()
        #expect(screen(model) == "noConnection")

        await line.set(.none)
        await model.retryConnection()
        #expect(screen(model) == "setup")
    }

    /// Two devices at setup: the second's PUT is refused, and the password
    /// it typed is tried against the keyring the first one made.
    @Test
    func setupThatLostTheRaceUnlocksWithTheTypedPasswordOrShowsItsRefusalOnTheUnlockScreen() async throws {
        defer { keychain.delete() }
        _ = try await launched()
        let typo = try device("second")
        defer { typo.keychain.delete() }
        await typo.model.beginSetup(password: "typo")
        #expect(screen(typo.model) == "unlock")
        #expect(typo.model.actionError == .wrongPassword)

        let right = try device("third")
        defer { right.keychain.delete() }
        await right.model.beginSetup(password: "pw")
        #expect(screen(right.model) == "ready")
        #expect(right.model.hasVerifiedPassword)
        #expect(right.keychain.read() == keychain.read(), "the device that lost the race does not hold the first one's key")
        #expect(try await keyringVersion() == 1, "the setup that lost the race wrote the keyring")
    }

    @Test
    func setupWithTheServerOutOfReachSaysToConnectAndKeepsNoKey() async throws {
        defer { keychain.delete() }
        await line.set(.keyringPutNeverArrives)
        let model = try AppModel(api: line, storeDirectory: directory, keychain: keychain)

        await model.beginSetup(password: "pw")
        #expect(model.actionError == .noConnection)
        #expect(screen(model) == "checking")
        #expect(keychain.read() == .notFound, "a setup the server never took kept its key")
        #expect(!model.hasVerifiedPassword)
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

/// The model's line to the fake server, which a test can drop: a keyring
/// request then fails as a lost connection does, where the fake itself
/// always answers.
private actor Line: NotesAPI {
    enum Fault {
        case none
        /// No keyring read reaches the server.
        case keyringReadsFail
        /// No keyring PUT reaches the server.
        case keyringPutNeverArrives
        /// A keyring PUT lands and its answer is lost.
        case keyringPutAnswerIsLost
    }

    private let server: FakeServerAPI
    private var fault = Fault.none
    private var beforeKeyringPut: (@Sendable () async throws -> Void)?

    init(to server: FakeServerAPI) {
        self.server = server
    }

    func set(_ fault: Fault) {
        self.fault = fault
    }

    /// Runs `act` once, while the next keyring PUT is on its way: what
    /// another device did between a change's read and its PUT.
    func beforeNextKeyringPut(_ act: @escaping @Sendable () async throws -> Void) {
        beforeKeyringPut = act
    }

    func changes(since: Int) async throws -> ChangesResponse {
        try await server.changes(since: since)
    }

    func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome {
        try await server.putNote(id: id, baseVersion: baseVersion, content: content)
    }

    func getKeyring() async throws -> KeyringState {
        if fault == .keyringReadsFail {
            throw NotesAPIError.network
        }
        return try await server.getKeyring()
    }

    func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
        if let act = beforeKeyringPut {
            beforeKeyringPut = nil
            try await act()
        }
        switch fault {
        case .keyringPutNeverArrives:
            throw NotesAPIError.network
        case .keyringPutAnswerIsLost:
            _ = try await server.putKeyring(baseVersion: baseVersion, blob: blob)
            throw NotesAPIError.network
        case .none, .keyringReadsFail:
            return try await server.putKeyring(baseVersion: baseVersion, blob: blob)
        }
    }
}
