import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import SQLite3
import Security
import Testing

@testable import Notes_iOS

@MainActor
@Suite
struct AppModelTests {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("notes-model-tests-" + UUID().uuidString, isDirectory: true)
    private let keychain = MasterKeychain.app(tempStoreSuffix: ".tests." + UUID().uuidString)
    private let api: FakeServerAPI
    private let line: Line

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keychain = keychain
        api = FakeServerAPI(directory: directory, masterKey: { try keychain.masterKey() })
        line = Line(to: api)
    }

    private struct NotReady: Error {}

    private func launched(password: String = "pw") async throws -> AppModel {
        let model = try AppModel(api: line, storeDirectory: directory, keychain: keychain)
        await model.beginSetup(password: password)
        guard case .ready = model.phase else {
            Issue.record("setup did not reach the notes: \(model.actionError?.text ?? "no sentence")")
            throw NotReady()
        }
        return model
    }

    private func relaunched() async throws -> AppModel {
        let model = try AppModel(api: line, storeDirectory: directory, keychain: keychain)
        await model.start()
        guard case .ready = model.phase else {
            Issue.record("the relaunch did not reach the notes, but \(screen(model))")
            throw NotReady()
        }
        return model
    }

    /// The caller deletes the Keychain item.
    private func device(_ name: String) throws -> (model: AppModel, keychain: MasterKeychain) {
        let keychain = MasterKeychain.app(tempStoreSuffix: ".tests." + UUID().uuidString)
        let model = try AppModel(api: line, storeDirectory: directory.appendingPathComponent(name), keychain: keychain)
        return (model, keychain)
    }

    private func screen(_ model: AppModel) -> String {
        switch model.phase {
        case .checking: "checking"
        case .noConnection: "noConnection"
        case .setup: "setup"
        case .unlock: "unlock"
        case .ready: "ready"
        }
    }

    private func noted(_ model: AppModel, _ text: String) throws -> String {
        model.newNote()
        let id = try #require(model.selectedNoteID, "New Note selected nothing")
        model.saveEdit(id: id, to: text)
        return id
    }

    private func locked(_ model: AppModel, id: String) async throws {
        model.pressLock()
        try await waitUntil("the seal") { model.selectedNote?.isLocked == true && model.lockPress == nil }
    }

    private func storedRows() throws -> [Note] {
        try storeElsewhere().notes()
    }

    private func storeElsewhere() throws -> LocalStore {
        try LocalStore(path: directory.appendingPathComponent("notes.sqlite"))
    }

    private func stored(_ id: String) throws -> Note? {
        try storedRows().first { $0.id == id }
    }

    private struct TimedOut: Error, CustomStringConvertible {
        let description: String
    }

    private func waitUntil(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TimedOut(description: "timed out waiting for \(what)")
    }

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

    /// The sync writes the same file from its actor, so this connection waits for a lock as the store's does.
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

    private func rowCount(_ id: String) throws -> Int {
        try scalar("SELECT COUNT(*) FROM notes WHERE id = '\(id)'")
    }

    private func tombstoneCount(_ id: String) throws -> Int {
        try scalar("SELECT COUNT(*) FROM notes WHERE id = '\(id)' AND deleted = 1")
    }

    private func moveServerKeyring(to keyring: Data) throws {
        var state = try serverState()
        state["keyringBlob"] = keyring.base64EncodedString()
        state["keyringVersion"] = (state["keyringVersion"] as? Int ?? 0) + 1
        try JSONSerialization.data(withJSONObject: state).write(to: serverStateURL, options: .atomic)
    }

    /// What another device's change leaves on the server: the next pull brings it.
    private func moveServerRow(_ id: String, to blob: Data, updatedAt: Int) throws {
        var state = try serverState()
        var notes = try #require(state["notes"] as? [String: [String: Any]], "the fake server's notes")
        var row = try #require(notes[id], "the fake server holds no row for the note")
        let nextSeq = (state["nextSeq"] as? Int ?? 0) + 1
        row["blob"] = blob.base64EncodedString()
        row["version"] = (row["version"] as? Int ?? 0) + 1
        row["seq"] = nextSeq
        row["updatedAt"] = updatedAt
        notes[id] = row
        state["notes"] = notes
        state["nextSeq"] = nextSeq
        try JSONSerialization.data(withJSONObject: state).write(to: serverStateURL, options: .atomic)
    }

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

        #expect(Message.couldNotEdit.text == "Notes couldn't save this change. Your next change saves the note.")
        #expect(Message.couldNotCreate.text == "Notes couldn't create a note. Try again.")
        #expect(Message.couldNotDelete.text == "Notes couldn't delete the note. Try again.")
        #expect(Message.couldNotUndo.text == "Notes couldn't undo the delete. Try again.")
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

    /// Edits land from a second connection until the row is sealed, so the last that landed fell inside the lock's KDFs.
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

    /// The moved keyring keeps the password, so the lock's own check passes and only the stale key stands before the seal.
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

        #expect(await model.changePassword(current: "pw", new: "pw2"))
        #expect(model.changeFailure == nil, "the change ended and the form has something to say")
        #expect(model.attentionLine == .leftNotes(updatedAt: [left.updatedAt]))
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
    func theLeftNotesSentenceStandsThroughAChangeThatFailsAndIsRemadeWhenOneFinishes() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        let named = AttentionLine.leftNotes(updatedAt: [left.updatedAt])
        #expect(model.attentionLine == named)

        await line.set(.keyringReadsFail)
        #expect(await model.changePassword(current: "pw2", new: "pw3") == false)
        #expect(model.attentionLine == named, "an attempt that could not reach the server took the sentence")
        await line.set(.none)
        #expect(await model.changePassword(current: "typo", new: "pw3") == false)
        #expect(model.attentionLine == named, "a typo in the current password took the sentence")

        #expect(await model.changePassword(current: "pw2", new: "pw3"))
        #expect(model.attentionLine == named, "a change that left the note again named nothing")

        let sealedUnder = try NotesCrypto.makeLockedNote("sealed elsewhere", id: left.id, password: "pw3").blob
        let sealedBefore = try #require(try stored(left.id)?.blob)
        _ = try storeElsewhere().replaceLockedBlobs(
            [BlobChange(id: left.id, expected: sealedBefore, blob: sealedUnder)], now: left.updatedAt)
        #expect(await model.changePassword(current: "pw3", new: "pw4"))
        #expect(model.leftNotes == [], "a change that moved the note kept it as left")
        #expect(model.attentionLine == nil, "a change that moved the note left its sentence")

        #expect(try await relaunched().attentionLine == nil, "the sentence outlived the session")
    }

    @Test
    func deletingANoteTheLeftNotesSentenceNamesTakesTheSentenceAndItsUndoBringsItBack() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        let named = AttentionLine.leftNotes(updatedAt: [left.updatedAt])
        #expect(model.attentionLine == named)

        model.delete(try #require(model.notes.first { $0.id == left.id }))
        #expect(model.attentionLine == .undoOffer, "the sentence names a note that is gone")

        model.undoDelete()
        #expect(model.attentionLine == named, "the undo brought the row back and not its sentence")
    }

    @Test
    func aLeftNoteTheSyncMovesIsNoLongerNamed() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        await model.syncNow()
        #expect(model.attentionLine == .leftNotes(updatedAt: [left.updatedAt]))

        let editedElsewhere = try NotesCrypto.makeLockedNote(
            "edited elsewhere", id: left.id, password: "another password 12"
        ).blob
        try moveServerRow(left.id, to: editedElsewhere, updatedAt: left.updatedAt + 60_000)

        await model.syncNow()
        #expect(try stored(left.id)?.updatedAt == left.updatedAt + 60_000, "the pull did not move the row")
        #expect(model.attentionLine == nil, "the sentence names a row the sync moved")
    }

    @Test
    func aLeftNoteTheSyncUnlocksIsNoLongerNamed() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        await model.syncNow()
        let masterKey = try #require(try keychain.masterKey())
        try moveServerRow(
            left.id, to: NotesCrypto.encryptNote("opened elsewhere", id: left.id, key: masterKey),
            updatedAt: left.updatedAt)

        await model.syncNow()
        #expect(try stored(left.id)?.isLocked == false, "the pull did not unlock the row")
        #expect(model.attentionLine == nil, "the sentence names a row that is no longer locked")
    }

    private func leftByAChange(_ model: AppModel) async throws -> (id: String, updatedAt: Int) {
        let stubborn = try noted(model, "sealed elsewhere")
        let sealedElsewhere = try NotesCrypto.makeLockedNote(
            "sealed elsewhere", id: stubborn, password: "another password 12"
        ).blob
        try #require(try storeElsewhere().sealPlainNote(id: stubborn, now: 1) { _ in sealedElsewhere })
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let left = try #require(try stored(stubborn))

        await model.changePassword(current: "pw", new: "pw2")
        try #require(model.attentionLine == .leftNotes(updatedAt: [left.updatedAt]), "the change left no row to ask about")
        return (stubborn, left.updatedAt)
    }

    @Test
    func theKeyringGoesUpBeforeTheCommitAndARefusedCommitIsRetriedByTheSameButton() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealedUnderOld = try #require(try stored(id)?.blob)
        try refuseWrites()

        #expect(await model.changePassword(current: "pw", new: "pw2") == false)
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

    @Test
    func aChangeStandsOnTheTypedCurrentPasswordNeverTheSessionsOwn() async throws {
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

    @Test
    func theLaunchDiscardsEveryEmptyNote() async throws {
        defer { keychain.delete() }
        let neverUploaded = UUID().uuidString.lowercased()
        try LocalStore(path: directory.appendingPathComponent("notes.sqlite")).createNote(id: neverUploaded, text: "", now: 1)
        let model = try await launched()
        #expect(try stored(neverUploaded) == nil, "the launch kept an empty note that was left")
        #expect(try serverRow(neverUploaded) == nil, "something was sent for a note that was never uploaded")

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
        // start returns after the launch's own sync, so the tombstone is already pushed.
        #expect(relaunched.notes.map(\.id) == [kept])
        #expect(try rowCount(uploaded) == 0, "the launch's tombstone was never pushed")
        #expect(try serverRow(uploaded)?["deleted"] as? Bool == true, "the launch sent no delete for the uploaded empty note")
    }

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

    @Test
    func aBlobRefusingTheSessionsPasswordWhileTheKeyringStillOpensSaysTheNoteWasLockedWithAnother() async throws {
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
        #expect(model.lockedDetail?.failure == Message.lockedWithAnotherPassword)
        #expect(model.hasVerifiedPassword, "a keyring that still opens under the session's password lost it")
        #expect(!model.isOpen(id))
    }

    @Test
    func aBlobAndTheKeyringRefusingTheSessionsPasswordSaysItChangedOnAnotherDevice() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealed = try #require(try stored(id)?.blob)
        let (elsewhere, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "another password 12")
        _ = try LocalStore(path: directory.appendingPathComponent("notes.sqlite")).replaceLockedBlobs(
            [BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1)
        let masterKey = try #require(try keychain.masterKey())
        try moveServerKeyring(to: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))

        model.selectedNoteID = nil
        model.selectedNoteID = id
        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }
        #expect(model.lockedDetail?.failure == Message.changedElsewhere)
        #expect(!model.hasVerifiedPassword, "the password the keyring refused stayed cached")
        #expect(!model.isOpen(id))
    }

    @Test
    func aLeftNotesRefusalOfTheSessionPasswordAsksForThePasswordItWasLockedWithAndTheSessionKeepsItsOwn() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)

        model.selectedNoteID = left.id
        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }
        #expect(model.lockedDetail?.failure == Message.lockedWithAnotherPassword)
        #expect(model.lockedDetail?.asksForPassword == true, "the detail offers no field for the password it asks for")
        #expect(model.hasVerifiedPassword, "the note's refusal dropped a password the keyring still opens under")
        #expect(!model.isOpen(left.id))
    }

    @Test
    func aTypoAtALeftNotesPromptIsSaidThereAndThePromptStaysAndTheSessionKeepsItsPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        model.selectedNoteID = left.id
        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }

        #expect(await model.openLockedNote(id: left.id, password: "typo") == .failed(.wrongPassword))
        #expect(model.lockedDetail?.asksForPassword == true, "a typo turned the detail back to the state with no field")
        #expect(model.hasVerifiedPassword, "a typo dropped the session's password")
    }

    @Test
    func aTypedPasswordThatOpensALeftNoteIsNotAdmittedWhileTheSessionHoldsItsOwn() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        model.selectedNoteID = left.id
        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }

        #expect(await model.openLockedNote(id: left.id, password: "another password 12") == .opened)
        #expect(model.isOpen(left.id))

        let plain = try noted(model, "plain")
        model.pressLock()
        try await waitUntil("the press's end") { model.lockPress == nil }
        #expect(model.lockSheet == nil, "the password that opened one note stood in for the session's")
        let blob = try #require(try stored(plain)?.blob, "the press sealed nothing")
        #expect(try NotesCrypto.unlockLockedNote(blob, id: plain, password: "pw2").text == "plain")
    }

    @Test
    func aKeyringReadThatSaysNothingOnARefusedOpenSaysSoKeepsTheSessionsPasswordAndIsTriedAgain() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealed = try #require(try stored(id)?.blob)
        let (elsewhere, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "another password 12")
        _ = try LocalStore(path: directory.appendingPathComponent("notes.sqlite")).replaceLockedBlobs(
            [BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1)
        await line.set(.keyringReadsAnswer500)

        model.selectedNoteID = nil
        model.selectedNoteID = id
        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }
        #expect(model.lockedDetail?.failure == Message.couldNotUnlock)
        #expect(model.lockedDetail?.asksForPassword == false, "a read that refused nothing asked for a password")
        #expect(model.hasVerifiedPassword, "a read that says nothing dropped the session's password")
        #expect(!model.isOpen(id))

        await line.set(.none)
        #expect(await model.openLockedNote(id: id) == .failed(Message.lockedWithAnotherPassword), "the open was not tried again")
    }

    @Test
    func aLeftNotesRefusalSaysWhatIsWrongWithTheKeyringAndKeepsTheSessionsPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)

        await line.set(.keyringReadsFail)
        model.selectedNoteID = left.id
        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }
        #expect(model.lockedDetail?.failure == Message.noConnection)
        #expect(model.hasVerifiedPassword, "a keyring read that failed for transport dropped the session's password")
        await line.set(.none)

        try moveServerKeyring(to: Data("AAAA".utf8))
        model.selectedNoteID = nil
        model.selectedNoteID = left.id
        try await waitUntil("the open's second failure") {
            model.lockedDetail?.failure == Message.keyringUnusable
        }
        #expect(model.hasVerifiedPassword, "a keyring that does not parse dropped a password it never checked")
    }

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
    func aLockPressWithNoKeyringOnTheServerEndsInSetupAndSealsNothing() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        // Pulled, not typed: an edit's own sync would come 2 s later and reach setup for the press.
        let id = UUID().uuidString.lowercased()
        try LocalStore(path: directory.appendingPathComponent("notes.sqlite")).createNote(id: id, text: "secret", now: 1)
        await model.syncNow()
        model.selectedNoteID = id
        try wipeServerKeyring()

        model.pressLock()
        try await waitUntil("the setup screen and the press's end") { screen(model) == "setup" && model.lockPress == nil }
        #expect(model.lockSheet == nil)
        #expect(try stored(id)?.isLocked == false, "a lock no keyring verified sealed the note")
    }

    @Test
    func aLockSheetSubmittedWithNoKeyringOnTheServerClosesAndEndsInSetup() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.selectedNoteID = id
        try wipeServerKeyring()
        model.pressLock()
        try #require(model.lockSheet != nil)

        await model.submitLockSheet(password: "pw")
        #expect(model.lockSheet == nil, "the sheet stayed up over a screen that is going away")
        try await waitUntil("the setup screen") { screen(model) == "setup" }
        #expect(try stored(id)?.isLocked == false, "a lock no keyring verified sealed the note")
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

    @Test
    func aStaleKeyTakesTheSessionDownToTheUnlockScreen() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let opened = try noted(model, "secret")
        try await locked(model, id: opened)
        #expect(await model.openLockedNote(id: opened) == .opened)
        let deleted = try noted(model, "deleted")
        _ = try noted(model, "plain")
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

    @Test
    func aChangeWithNoKeyringOnTheServerEndsTheFormAndSetupFollows() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        try wipeServerKeyring()

        #expect(await model.changePassword(current: "pw", new: "pw2"), "the form stayed over a screen that is going away")
        #expect(model.changeFailure == nil, "a form that is closing was given a sentence")
        try await waitUntil("the setup screen") { screen(model) == "setup" }
    }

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
    func aSealedLockedRowTheSessionHasNotOpenDeletesAndItsUndoBringsItsLockBackUploadedOrNot() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let uploaded = try noted(model, "uploaded")
        try await locked(model, id: uploaded)
        await model.syncNow()
        try #require(try serverRow(uploaded) != nil, "the row never reached the server")
        let neverUploaded = try noted(model, "never uploaded")
        try await locked(model, id: neverUploaded)
        try #require(try serverRow(neverUploaded) == nil, "the row reached the server")
        #expect(!model.isOpen(uploaded), "the lock left a copy open")
        #expect(!model.isOpen(neverUploaded), "the lock left a copy open")
        let blobs = try [uploaded, neverUploaded].map { try #require(try stored($0)?.blob) }

        for (id, blob) in zip([uploaded, neverUploaded], blobs) {
            model.delete(try #require(model.notes.first { $0.id == id }))
            #expect(try stored(id) == nil, "the locked row stayed")
            model.undoDelete()
            let back = try #require(try stored(id), "the undo did not bring the locked row back")
            #expect(back.text == nil, "the restored row lost its lock")
            #expect(back.blob == blob, "the undo brought another blob back")
        }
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

    @Test
    func aSecondDeviceUnlocksWithTheFirstsPasswordAndKeepsItsKey() async throws {
        defer { keychain.delete() }
        _ = try await launched()
        let second = try device("second")
        defer { second.keychain.delete() }

        await second.model.start()
        #expect(screen(second.model) == "unlock")
        #expect(second.model.unlockPrompt == .unlockFirstDevicePrompt)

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
    func aKeychainReadThatFailsAtLaunchAsksForThePasswordUnderTheKeychainSentenceAndKeepsTheItem() async throws {
        defer { keychain.delete() }
        _ = try await launched()
        let saved = keychain.read()
        guard case .key = saved else {
            Issue.record("setup kept no key in the Keychain: \(saved)")
            return
        }
        // The service setup wrote to, with the read alone refused.
        let failing = MasterKeychain(
            service: keychain.service, add: MasterKeychain.systemAdd, copy: { _, _ in errSecInteractionNotAllowed })
        let model = try AppModel(api: line, storeDirectory: directory, keychain: failing)

        await model.start()
        #expect(screen(model) == "unlock")
        #expect(model.unlockPrompt == .unlockPasswordPrompt)
        #expect(model.actionError == .unlockKeychainUnreadable)
        #expect(keychain.read() == saved, "the launch's failed read touched the Keychain item")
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

    @Test
    func aOneCharacterPasswordSetsUp() async throws {
        defer { keychain.delete() }
        _ = try await launched(password: "a")
    }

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
        #expect(Message.couldNotUnlock.text == "Notes couldn't unlock the note. Try again.")
        let anotherPassword = "This note wasn't locked with your current password. Enter the password it was locked with."
        #expect(Message.lockedWithAnotherPassword.text == anotherPassword)
    }
}

private actor Line: NotesAPI {
    enum Fault {
        case none
        case keyringReadsFail
        case keyringPutNeverArrives
        case keyringPutAnswerIsLost
        case keyringReadsAnswer500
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
        switch fault {
        case .keyringReadsFail:
            throw NotesAPIError.network
        case .keyringReadsAnswer500:
            throw NotesAPIError.serverError(500)
        case .none, .keyringPutNeverArrives, .keyringPutAnswerIsLost:
            break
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
        case .none, .keyringReadsFail, .keyringReadsAnswer500:
            return try await server.putKeyring(baseVersion: baseVersion, blob: blob)
        }
    }
}
