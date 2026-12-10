import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import SQLite3
import Security
import Testing
import os

@testable import Notes_iOS

@MainActor
@Suite
struct AppModelTests {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("notes-model-tests-" + UUID().uuidString, isDirectory: true)
    private let keychain = MasterKeychain(tempStoreSuffix: ".tests." + UUID().uuidString)
    private let api: FakeServerAPI
    private let line: Line
    private let otherConnection: LocalStore
    private let storePath: URL

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keychain = keychain
        api = FakeServerAPI(
            directory: directory, masterKey: { () throws(KeychainReadFailure) -> SymmetricKey? in try keychain.masterKey() })
        line = Line(to: api)
        storePath = directory.appendingPathComponent("notes.sqlite")
        otherConnection = try LocalStore(path: storePath)
    }

    private struct DidNot: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private func launched(password: String = "pw") async throws -> AppModel {
        let model = try openModel(keychain: keychain)
        await model.beginSetup(password: password)
        guard case .ready = model.phase else {
            throw DidNot("the setup ended on \(screen(model)): \(model.actionError?.text ?? "no sentence")")
        }
        return model
    }

    private func relaunched(idiom: Idiom = .phone) async throws -> AppModel {
        let model = try openModel(keychain: keychain, idiom: idiom)
        await model.start()
        guard case .ready = model.phase else { throw DidNot("the relaunch ended on \(screen(model))") }
        return model
    }

    /// The caller deletes the Keychain item.
    private func device(_ name: String) throws -> (model: AppModel, keychain: MasterKeychain) {
        let keychain = MasterKeychain(tempStoreSuffix: ".tests." + UUID().uuidString)
        return (try openModel(keychain: keychain, in: name), keychain)
    }

    private func openModel(
        keychain: MasterKeychain, idiom: Idiom = .phone, in folder: String? = nil
    ) throws -> AppModel {
        let storeFolder = folder.map { directory.appendingPathComponent($0) } ?? directory
        try FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        return AppModel(
            api: line, store: try LocalStore(path: storeFolder.appendingPathComponent("notes.sqlite")),
            keychain: keychain, idiom: idiom)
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
        model.openNewNote()
        guard let id = model.selectedNoteID else { throw DidNot("New Note selected nothing to type into") }
        model.saveEdit(id: id, to: text)
        return id
    }

    @discardableResult
    private func change(_ model: AppModel, current: String, new: String) async -> Bool {
        model.changePasswordFormOpened()
        return await model.changePassword(current: current, new: new)
    }

    private func locked(_ model: AppModel, id: String) async throws {
        model.pressLock()
        try await waitUntil("the seal") { model.selectedNote?.isLocked == true && model.lockPress == nil }
    }

    private func storedRows() throws -> [Note] {
        try otherConnection.notes()
    }

    private func stored(_ id: String) throws -> Note? {
        try storedRows().first { $0.id == id }
    }

    private func waitUntil(_ what: String, _ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<1_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw DidNot("timed out waiting for \(what)")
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
        guard case .present(let keyring) = try await api.keyring() else { return nil }
        return keyring.version
    }

    /// The sync writes the same file from its actor, so this connection waits for a lock as the store's does.
    private func connect() throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open(storePath.path, &db) == SQLITE_OK, let opened = db else {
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
        #expect(model.storeFailure == .edit, "the store's refusal lost the attempt it refused")
        #expect(model.noteStoreFailure == Message.couldNotEdit)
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
    func aKeystrokeOverANoteLockedMeanwhileKeepsARefusedEditsTypingAndItsSentence() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "typed")
        try refuseWrites()
        model.saveEdit(id: id, to: "typed more")
        try allowWrites()
        let sealed = try NotesCrypto.makeLockedNote("typed", id: id, password: "pw").blob
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealed })

        model.saveEdit(id: id, to: "typed more!")
        #expect(model.storeFailure == .edit, "a keystroke over the lock ended the refused edit's sentence")
        #expect(model.noteStoreFailure == Message.couldNotEdit)
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "typed more", "the keystroke over the lock took the refused typing")
        #expect(try stored(id)?.blob == sealed, "the keystroke over the lock wrote")
    }

    @Test
    func aRefusedCreateAndDeleteSaySoInTheAttentionLineAndLeaveTheList() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "one")
        try refuseWrites()

        model.openNewNote()
        #expect(model.storeFailure == .create, "the store's refusal lost the attempt it refused")
        #expect(model.attentionLine == .storeFailure(Message.couldNotCreate))
        #expect(model.noteStoreFailure == nil)
        #expect(try storedRows().count == 1)

        model.delete(try #require(model.notes.first))
        #expect(model.storeFailure == .delete, "the store's refusal lost the attempt it refused")
        #expect(model.attentionLine == .storeFailure(Message.couldNotDelete))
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
        #expect(model.storeFailure == .undo, "the store's refusal lost the attempt it refused")
        #expect(model.attentionLine == .storeFailure(Message.couldNotUndo))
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
        #expect(model.storeFailure == .read, "the store's refusal lost the attempt it refused")
        #expect(model.noteStoreFailure == Message.couldNotRead)
        #expect(model.notes.map(\.text) == ["kept"], "the refused read changed the list")
    }

    @Test
    func aRefusedReadWithNoNoteOpenSaysSoInTheAttentionLine() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        _ = try noted(model, "kept")
        model.selectedNoteID = nil
        try exec("DROP TABLE notes")
        // Offline, the sync says nothing of its own, which would stand over the read's sentence.
        await line.set(.keyringReadsFail)

        await model.syncNow()
        #expect(model.storeFailure == .read, "the store's refusal lost the attempt it refused")
        #expect(model.noteStoreFailure == nil, "the read's sentence stands under a note that is not open")
        #expect(model.attentionLine == .storeFailure(Message.couldNotRead), "the read's sentence is nowhere with no note open")
    }

    @Test
    func theKeychainAndTheDamagedRecordSentencesAreTheSameOnEveryScreen() async throws {
        defer { keychain.delete() }
        let unreadable = Sync(
            store: otherConnection, api: api, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
            masterKey: { () throws(KeychainReadFailure) -> SymmetricKey? in throw KeychainReadFailure.unreadable })
        guard case .failed(let keychainSentence) = await unreadable.syncNow() else {
            throw DidNot("a Keychain read that fails did not fail the sync")
        }
        #expect(keychainSentence == Message.unlockKeychainUnreadable.text)

        _ = try await launched()
        try await api.replaceKeyring(with: Data("AAAA".utf8))
        let keychain = keychain
        let damaged = Sync(
            store: otherConnection, api: api, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
            masterKey: { () throws(KeychainReadFailure) -> SymmetricKey? in try keychain.masterKey() })
        guard case .failed(let recordSentence) = await damaged.syncNow() else {
            throw DidNot("a keyring that does not parse did not fail the sync")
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
        #expect(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true))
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

        model.pressLock()
        var landed = "secret"
        for edit in 1...2_000 {
            let text = "edited elsewhere \(edit)"
            guard try otherConnection.setText(id: id, text: text, now: nowMs()) else { break }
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
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: "pw"))

        model.pressLock()
        try #require(model.lockPress?.isWorking == true, "the press started no seal")
        await model.syncNow()
        guard case .unlock = model.phase else { throw DidNot("the stale key did not bring the unlock screen up") }
        #expect(model.lockPress == nil, "the press's working state outlived its session")
        // No reading shows the press's end, so the row is read once its seal cannot be running any more.
        try await Task.sleep(for: .seconds(4))
        #expect(try stored(id)?.text == "secret", "a lock that outlived its session sealed the note")
        #expect(!model.hasVerifiedPassword, "a lock that outlived its session kept its password")
    }

    @Test
    func aKeystrokeOnANoteLockedMeanwhileWritesNothingAndTheBlobStands() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let blob = try NotesCrypto.makeLockedNote("secret", id: id, password: "pw").blob
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in blob })

        model.saveEdit(id: id, to: "secret, typed over the lock")
        let row = try #require(try stored(id))
        #expect(row.blob == blob)
        #expect(row.text == nil)
        #expect(model.storeFailure == nil)
        #expect(model.selectedNote?.isLocked == true, "the screen still shows the note as plain")
        #expect(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: false, isWorking: true))
    }

    @Test
    func aLockedNoteThatDoesNotOpenUnderTheCurrentPasswordIsLeftAndNamedAndTheChangeGoesThrough() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let stubborn = try noted(model, "sealed elsewhere")
        let sealedElsewhere = try NotesCrypto.makeLockedNote(
            "sealed elsewhere", id: stubborn, password: "another password 12"
        ).blob
        try #require(try otherConnection.sealPlainNote(id: stubborn, now: 1) { _ in sealedElsewhere })
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let left = try #require(try stored(stubborn))

        #expect(await change(model, current: "pw", new: "pw2"))
        #expect(model.changeFailure == nil, "the change ended and the form has something to say")
        #expect(model.attentionLine == .leftNotes(updatedAt: [left.updatedAt]))
        guard case .present(let keyring) = try await api.keyring() else {
            throw DidNot("the server holds no keyring")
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
        #expect(await change(model, current: "pw2", new: "pw3") == false)
        #expect(model.attentionLine == named, "an attempt that could not reach the server took the sentence")
        await line.set(.none)
        #expect(await change(model, current: "typo", new: "pw3") == false)
        #expect(model.attentionLine == named, "a typo in the current password took the sentence")

        #expect(await change(model, current: "pw2", new: "pw3"))
        #expect(model.attentionLine == named, "a change that left the note again named nothing")

        let sealedUnder = try NotesCrypto.makeLockedNote("sealed elsewhere", id: left.id, password: "pw3").blob
        let sealedBefore = try #require(try stored(left.id)?.blob)
        _ = try otherConnection.replaceLockedBlobs(
            [BlobChange(id: left.id, expected: sealedBefore, blob: sealedUnder)], now: left.updatedAt)
        #expect(await change(model, current: "pw3", new: "pw4"))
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

        let editedElsewhere = try NotesCrypto.makeLockedNote(
            "edited elsewhere", id: left.id, password: "another password 12"
        ).blob
        try await api.replaceRow(left.id, with: editedElsewhere, updatedAt: left.updatedAt + 60_000)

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
        try await api.replaceRow(
            left.id, with: NotesCrypto.encryptNote("opened elsewhere", id: left.id, key: masterKey),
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
        try #require(try otherConnection.sealPlainNote(id: stubborn, now: 1) { _ in sealedElsewhere })
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let left = try #require(try stored(stubborn))

        await change(model, current: "pw", new: "pw2")
        await model.syncNow()
        guard model.attentionLine == .leftNotes(updatedAt: [left.updatedAt]) else {
            throw DidNot(
                "the change left no row to ask about: \(model.attentionLine.map(String.init(describing:)) ?? "no sentence")")
        }
        return (stubborn, left.updatedAt)
    }

    @Test
    func theKeyringGoesUpBeforeTheCommitAndARefusedCommitLandsAtTheNextSyncWithNoNetworkOfItsOwn() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealedUnderOld = try #require(try stored(id)?.blob)
        try refuseWrites()

        #expect(await change(model, current: "pw", new: "pw2"), "the form stayed over a commit nothing in it retries")
        #expect(try await keyringVersion() == 2)
        #expect(try stored(id)?.blob == sealedUnderOld, "the refused commit landed")
        #expect(model.changeFailure == nil, "the form was given the kept commit's sentence")
        #expect(model.attentionLine == .changeNotFinished)
        #expect(model.hasPendingCommit)

        try allowWrites()
        await model.syncNow()
        #expect(!model.hasPendingCommit, "the sync left the kept commit standing")
        #expect(model.attentionLine == nil)
        #expect(try await keyringVersion() == 2, "the retry sent the keyring again")
        let blob = try #require(try stored(id)?.blob)
        #expect(blob != sealedUnderOld)
        #expect(throws: (any Error).self) { try NotesCrypto.unlockLockedNote(sealedUnderOld, id: id, password: "pw2") }
        _ = try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw2")
    }

    @Test
    func aKeptCommitLandsWhenTheAppBecomesActive() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        try refuseWrites()
        await change(model, current: "pw", new: "pw2")
        try #require(model.hasPendingCommit)
        try allowWrites()

        model.appBecameActive()
        try await waitUntil("the kept commit's landing") { !model.hasPendingCommit }
        let blob = try #require(try stored(id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw2").text == "secret")
    }

    @Test
    func aChangeAttemptedWhileACommitIsKeptLandsTheKeptOneFirstAndSendsNothingWhileItCannot() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealedUnderOld = try #require(try stored(id)?.blob)
        try refuseWrites()
        await change(model, current: "pw", new: "pw2")
        try #require(model.hasPendingCommit)

        #expect(await change(model, current: "pw2", new: "pw3") == false, "a change ran while a commit was kept")
        #expect(try await keyringVersion() == 2, "a change attempted over a kept commit sent the keyring")
        #expect(model.changeFailure == Message.changeNotFinished, "the form did not say why the change did not run")
        #expect(model.hasPendingCommit)
        #expect(try stored(id)?.blob == sealedUnderOld, "a change attempted over a kept commit wrote the row")

        try allowWrites()
        #expect(await change(model, current: "pw2", new: "pw3"))
        #expect(!model.hasPendingCommit)
        #expect(try await keyringVersion() == 3)
        let blob = try #require(try stored(id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw3").text == "secret")
    }

    @Test
    func aSettleWriteTheStoreRefusesLeavesTheNoteAsItIsNamesItAndTheChangeFinishes() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let arriving = try noted(model, "arrives sealed")
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealedElsewhere = try NotesCrypto.makeLockedNote("arrives sealed", id: arriving, password: "pw").blob
        await line.beforeNextKeyringPut {
            _ = try otherConnection.sealPlainNote(id: arriving, now: 1) { _ in sealedElsewhere }
        }
        // The trigger waits for a locked row: the seal that brings it in writes a plain one, the settle a locked one.
        try exec(
            "CREATE TRIGGER refuse_settle BEFORE UPDATE ON notes WHEN OLD.id = '\(arriving)' AND OLD.text IS NULL "
                + "BEGIN SELECT RAISE(ABORT, 'refused'); END")
        defer { try? exec("DROP TRIGGER IF EXISTS refuse_settle") }

        #expect(await change(model, current: "pw", new: "pw2"))
        #expect(model.changeFailure == nil, "a note the store kept failed the change")
        let left = try #require(try stored(arriving))
        #expect(model.leftNotes == [LeftNote(id: arriving, updatedAt: left.updatedAt)], "the note the store kept is not named")
        #expect(model.attentionLine == .leftNotes(updatedAt: [left.updatedAt]))
        #expect(try stored(arriving)?.blob == sealedElsewhere, "the refused write changed the row")
    }

    @Test
    func aChangeWhoseFormClosedWhileItWasBeingSentGoesOnAndEndsAsALeftNotesSentence() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let stubborn = try noted(model, "sealed elsewhere")
        let sealedElsewhere = try NotesCrypto.makeLockedNote(
            "sealed elsewhere", id: stubborn, password: "another password 12"
        ).blob
        try #require(try otherConnection.sealPlainNote(id: stubborn, now: 1) { _ in sealedElsewhere })
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let left = try #require(try stored(stubborn))
        await line.beforeNextKeyringPut { try await Task.sleep(for: .milliseconds(1_500)) }

        model.changePasswordFormOpened()
        let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.isChangeRunning, "the change ended before its PUT")
        model.changePasswordFormClosed()
        #expect(model.isChangeRunning, "the form's closing ended the change")

        #expect(await attempt.value)
        #expect(model.changeFailure == nil, "a finished change left a sentence for a form that is gone")
        #expect(model.attentionLine == .leftNotes(updatedAt: [left.updatedAt]))
        #expect(try await keyringVersion() == 2, "the form's closing kept the keyring from the server")
    }

    @Test
    func aWrongTypedCurrentPasswordKeepsTheSessionsVerifiedPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        try #require(model.hasVerifiedPassword)

        #expect(await change(model, current: "not it", new: "pw2") == false)
        #expect(model.changeFailure == Message.wrongPassword)
        #expect(
            model.hasVerifiedPassword,
            "a typo in Change Password's current field dropped the session's verified password, which is still right")
        #expect(try await keyringVersion() == 1, "a wrong current password sent the keyring")
    }

    @Test
    func anEmptyNoteLeftBeforeItsFirstUploadIsGone() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        model.openNewNote()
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
        model.openNewNote()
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
        try otherConnection.createNote(id: neverUploaded, text: "", now: 1)
        let model = try await launched()
        #expect(try stored(neverUploaded) == nil, "the launch kept an empty note that was left")
        #expect(await api.row(neverUploaded) == nil, "something was sent for a note that was never uploaded")

        let kept = try noted(model, "kept")
        model.openNewNote()
        let uploaded = try #require(model.selectedNoteID, "New Note selected nothing")
        model.saveEdit(id: uploaded, to: "typed")
        await model.syncNow()
        model.saveEdit(id: uploaded, to: "")
        await model.syncNow()
        let relaunched = try openModel(keychain: keychain)
        await relaunched.start()
        guard case .ready = relaunched.phase else { throw DidNot("the relaunch ended on \(screen(relaunched))") }
        // start returns after the launch's own sync, so the tombstone is already pushed.
        #expect(relaunched.notes.map(\.id) == [kept])
        #expect(try rowCount(uploaded) == 0, "the launch's tombstone was never pushed")
        #expect(await api.row(uploaded)?.isDeleted == true, "the launch sent no delete for the uploaded empty note")
    }

    @Test
    func newNoteOnTheSetupAndUnlockScreensWritesNothingAndTheMacStartsOnAListedNote() async throws {
        defer { keychain.delete() }
        let setup = try openModel(keychain: keychain, idiom: .mac)
        await setup.start()
        try #require(screen(setup) == "setup")
        setup.openNewNote()
        #expect(try storedRows().isEmpty, "New Note on the setup screen wrote a row")
        await setup.beginSetup(password: "pw")
        #expect(setup.selectedNoteID == nil, "the setup left a selection with no note behind it")
        let kept = try noted(setup, "kept")

        keychain.delete()
        let model = try openModel(keychain: keychain, idiom: .mac)
        await model.start()
        try #require(screen(model) == "unlock")
        #expect(!model.isNewNoteEnabled, "New Note is offered on the unlock screen")
        model.openNewNote()
        #expect(try storedRows().map(\.id) == [kept], "New Note on the unlock screen wrote a row")
        await model.unlock(with: "pw")
        #expect(model.selectedNoteID == kept, "the unlock selected \(model.selectedNoteID ?? "no note"), not the listed one")
        #expect(model.isNewNoteEnabled)
    }

    @Test
    func aNewNotePressOnTheEmptyNoteThatIsOpenCreatesNothingAndAsksForTheFocusAgain() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        model.openNewNote()
        let id = try #require(model.selectedNoteID, "New Note selected nothing")
        let first = try #require(model.focusRequest, "New Note asked for no focus")

        model.openNewNote()
        #expect(model.selectedNoteID == id)
        let again = try #require(model.focusRequest, "the second press took the focus request")
        #expect(again.noteID == id)
        #expect(again != first, "the second press asked nothing the editor showing the note can tell from the first")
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
        #expect(await model.openLockedNote(id: id) == .opened)
        _ = try otherConnection.replaceLockedBlobs(
            [BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1)

        await model.syncNow()
        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }
        #expect(model.lockedDetail?.failure == Message.lockedWithAnotherPassword)
        #expect(model.hasVerifiedPassword, "a keyring that still opens under the session's password lost it")
        #expect(!model.isOpen(id))

        model.selectedNoteID = nil
        model.selectedNoteID = id
        #expect(
            model.lockedDetail == LockedDetail(noteID: id, isJustSealed: false, isWorking: true),
            "selecting it again opened nothing by itself")
    }

    @Test
    func aBlobAndTheKeyringRefusingTheSessionsPasswordSaysItChangedOnAnotherDevice() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealed = try #require(try stored(id)?.blob)
        let (elsewhere, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "another password 12")
        #expect(await model.openLockedNote(id: id) == .opened)
        _ = try otherConnection.replaceLockedBlobs(
            [BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1)
        let masterKey = try #require(try keychain.masterKey())
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))

        model.saveEdit(id: id, to: "typed over the moved row")
        try await waitUntil("the keyring's refusal") { model.lockedDetail?.failure == Message.changedElsewhere }
        #expect(model.lockedDetail?.asksForPassword == true, "the detail offers no field for the password it asks for")
        #expect(!model.hasVerifiedPassword, "the password the keyring refused is still kept for the session")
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
    func aLeftNoteOpenedWithItsPasswordMovesToTheSessionsAndIsNoLongerNamed() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        model.selectedNoteID = left.id
        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }

        #expect(await model.openLockedNote(id: left.id, password: "another password 12") == .opened)
        let moved = try #require(try stored(left.id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(moved, id: left.id, password: "pw2").text == "sealed elsewhere")
        #expect(model.leftNotes == [], "the moved note is still counted as left")
        #expect(model.attentionLine == nil, "the left-notes sentence outlived the last left note")
        #expect(model.isOpen(left.id))
        #expect(try stored(left.id)?.updatedAt == left.updatedAt, "the move dated the note as edited now")

        model.saveEdit(id: left.id, to: "edited after the move")
        let edited = try #require(try stored(left.id)?.blob)
        #expect(
            try NotesCrypto.unlockLockedNote(edited, id: left.id, password: "pw2").text == "edited after the move",
            "the open copy went on sealing under the old password")
    }

    @Test
    func aNoteOpenedWithThePasswordAnotherDeviceChangedToIsNotMovedToTheSessionsStaleOne() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "sealed elsewhere")
        let masterKey = try #require(try keychain.masterKey())
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "pw2"))
        let sealedElsewhere = try NotesCrypto.makeLockedNote("sealed elsewhere", id: id, password: "pw2").blob
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealedElsewhere })
        model.selectedNoteID = nil
        await model.syncNow()
        // The staleness read waits, so the session still holds the password the keyring no longer opens under.
        await line.holdNextKeyringRead()
        model.selectedNoteID = id
        try await waitUntil("the staleness read") { await line.heldReadCount == 1 }
        try #require(model.hasVerifiedPassword)

        #expect(await model.openLockedNote(id: id, password: "pw2") == .opened)
        let blob = try #require(try stored(id)?.blob)
        #expect(blob == sealedElsewhere, "the note was sealed again under the session's stale password")
        #expect(model.isOpen(id))
        await line.releaseHeldRead()
    }

    @Test
    func theAccountsPasswordTypedOfflineAtALeftNoteSaysToConnectAndIsNotCalledIncorrect() async throws {
        defer { keychain.delete() }
        let left = try await leftByAChange(try await launched())
        let model = try await relaunched()
        model.selectedNoteID = left.id
        await line.set(.keyringReadsFail)

        #expect(await model.openLockedNote(id: left.id, password: "pw2") == .failed(.noConnection))
        #expect(!model.hasVerifiedPassword)
    }

    @Test
    func aPasswordChangeKeepsEachLockedNotesEditDate() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let arriving = try noted(model, "arrives sealed")
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealedAt = try #require(try stored(id)?.updatedAt)
        let sealedElsewhere = try NotesCrypto.makeLockedNote("arrives sealed", id: arriving, password: "pw").blob
        await line.beforeNextKeyringPut {
            _ = try otherConnection.sealPlainNote(id: arriving, now: 1) { _ in sealedElsewhere }
        }
        try await Task.sleep(for: .milliseconds(5))

        #expect(await change(model, current: "pw", new: "pw2"))
        #expect(try stored(id)?.updatedAt == sealedAt, "the commit dated the note as edited now")
        #expect(try stored(arriving)?.updatedAt == 1, "the settle dated the note as edited now")
        #expect(try stored(arriving)?.blob != sealedElsewhere, "the settle moved nothing")
    }

    @Test
    func aKeptCommitLandingDoesNotBringBackAPasswordDroppedSinceTheChange() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        _ = try noted(model, "plain")
        try refuseWrites()
        await change(model, current: "pw", new: "pw2")
        try #require(model.hasPendingCommit)
        let masterKey = try #require(try keychain.masterKey())
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "pw3"))
        model.pressLock()
        try await waitUntil("the lock sheet") { model.lockSheet != nil }
        try #require(!model.hasVerifiedPassword)
        model.lockSheetDismissed()
        try allowWrites()

        await model.syncNow()
        #expect(!model.hasPendingCommit, "the kept commit did not land")
        #expect(!model.hasVerifiedPassword, "the kept commit brought back the password the keyring refused")
    }

    @Test
    func aTypedPasswordTheKeyringRefusesOpensItsNoteAndIsNotAdopted() async throws {
        defer { keychain.delete() }
        let left = try await leftByAChange(try await launched())
        let model = try await relaunched()
        model.selectedNoteID = left.id
        try #require(model.lockedDetail?.noteID == left.id)

        #expect(await model.openLockedNote(id: left.id, password: "another password 12") == .opened)
        #expect(!model.hasVerifiedPassword, "a password the keyring refuses was adopted for the session")
        let plain = try noted(model, "plain")
        model.pressLock()
        #expect(model.lockSheet?.noteID == plain, "the lock did not ask for the password")
        #expect(model.lockSheet?.failure == nil, "the lock opened on a sentence")
    }

    @Test
    func aTypedPasswordThatOpensItsNoteIsAdoptedOnlyOnceTheKeyringTakesIt() async throws {
        defer { keychain.delete() }
        let first = try await launched()
        let id = try noted(first, "secret")
        try await locked(first, id: id)
        let model = try await relaunched()
        model.selectedNoteID = id
        await line.set(.keyringReadsFail)

        #expect(await model.openLockedNote(id: id, password: "pw") == .opened, "the open needed the server")
        #expect(!model.hasVerifiedPassword, "a password the keyring never checked was adopted")
    }

    @Test
    func theCurrentPasswordTypedAtALeftNoteSaysItWasLockedWithAnotherAndIsAdopted() async throws {
        defer { keychain.delete() }
        let left = try await leftByAChange(try await launched())
        let model = try await relaunched()
        model.selectedNoteID = left.id
        try #require(model.lockedDetail?.noteID == left.id)

        #expect(await model.openLockedNote(id: left.id, password: "pw2") == .failed(.lockedWithAnotherPassword))
        #expect(model.lockedDetail?.asksForPassword == true)
        #expect(model.hasVerifiedPassword, "the password the keyring takes was not kept for the session")
    }

    @Test(arguments: [LockedNoteKeyring.unreachable, .sayingNothing, .damaged])
    func aLeftNoteAsksForItsPasswordAtOnceWhateverTheKeyringReadSaysAndOpensWithIt(keyring: LockedNoteKeyring) async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        switch keyring {
        case .unreachable:
            await line.set(.keyringReadsFail)
        case .sayingNothing:
            await line.set(.keyringReadsAnswer500)
        case .damaged:
            try await api.replaceKeyring(with: Data("AAAA".utf8))
        }

        model.selectedNoteID = left.id
        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }
        #expect(model.lockedDetail?.failure == Message.lockedWithAnotherPassword)
        #expect(model.lockedDetail?.asksForPassword == true, "the detail offers no field for the password it asks for")
        #expect(model.hasVerifiedPassword, "a keyring read that refused nothing dropped the session's password")
        #expect(await model.openLockedNote(id: left.id, password: "another password 12") == .opened)
        #expect(model.isOpen(left.id))
    }

    @Test
    func aKeyringRefusingTheSessionsPasswordSaysItChangedOnAnotherDevice() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let masterKey = try #require(try keychain.masterKey())
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))

        model.pressLock()
        try await waitUntil("the lock sheet") { model.lockSheet != nil }
        #expect(model.lockSheet?.failure == Message.changedElsewhere)
        #expect(model.lockPress == nil, "the refusal was said where no field is")
        #expect(!model.hasVerifiedPassword, "the password the record refused is still kept for the session")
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
        #expect(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true))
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
        #expect(model.lockSheet == LockSheet(noteID: id, isWorking: false, failure: .wrongPassword))
        #expect(try stored(id)?.isLocked == false, "a typo sealed the note")

        await model.submitLockSheet(password: "pw")
        #expect(model.lockSheet == nil, "the sheet did not take the submit after a typo")
        #expect(try stored(id)?.isLocked == true)
    }

    @Test
    func aCancelledLockSheetClosesAndTheNextPressOpensItWithNoSentence() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.selectedNoteID = id
        model.pressLock()
        await model.submitLockSheet(password: "typo")
        try #require(model.lockSheet?.failure == .wrongPassword, "the sheet was dismissed with no sentence to keep")

        model.lockSheetDismissed()
        #expect(model.lockSheet == nil, "a dismissed sheet was left to present again")

        model.pressLock()
        #expect(model.lockSheet == LockSheet(noteID: id), "the next press opened the sheet with an old sentence")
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
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))

        model.pressLock()
        model.selectedNoteID = nil
        try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
        #expect(model.lockPress == LockPress(noteID: id, isWorking: false, failure: .changedElsewhere))
        #expect(model.lockSheet == nil, "a sheet opened over a note that is not on screen")
    }

    @Test
    func aLockPressWithNoKeyringOnTheServerEndsInSetupAndSealsNothing() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        // Pulled, not typed: an edit's own sync would come 2 s later and reach setup for the press.
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "secret", now: 1)
        await model.syncNow()
        model.selectedNoteID = id
        try await api.removeKeyring()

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
        try await api.removeKeyring()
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
        try await api.replaceKeyring(with: Data("AAAA".utf8))

        model.pressLock()
        try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
        #expect(model.lockPress == LockPress(noteID: id, isWorking: false, failure: .keyringUnusable))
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
        try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
        #expect(model.lockPress == LockPress(noteID: id, isWorking: false, failure: .noConnectionToLock))
        #expect(try stored(id)?.isLocked == false, "a lock no keyring verified sealed the note")
        #expect(model.hasVerifiedPassword, "a lost connection dropped a password nothing refused")
    }

    @Test
    func aLockPressRefusalLineEndsWhenTheSelectionLeavesItsNote() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        await line.set(.keyringReadsFail)

        model.pressLock()
        try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
        #expect(model.lockPress?.failure == .noConnectionToLock)

        model.selectedNoteID = nil
        #expect(model.lockPress == nil, "the refusal line stands on for a note that is not selected")
        model.selectedNoteID = id
        #expect(model.lockPress == nil, "the refusal line stood again on the note it was left with")
        #expect(model.isLockNoteEnabled)
    }

    @Test
    func aRefusedCreateDeleteAndUndoSentenceStandsThroughASelectionChange() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let one = try noted(model, "one")
        let two = try noted(model, "two")
        try refuseWrites()

        model.openNewNote()
        #expect(model.storeFailure == .create)
        model.selectedNoteID = one
        #expect(
            model.attentionLine == .storeFailure(Message.couldNotCreate), "a selection change ended a refused create's sentence")

        model.delete(try #require(model.notes.first { $0.id == two }))
        #expect(model.storeFailure == .delete)
        model.selectedNoteID = two
        #expect(
            model.attentionLine == .storeFailure(Message.couldNotDelete), "a selection change ended a refused delete's sentence")

        try allowWrites()
        model.selectedNoteID = one
        model.delete(try #require(model.notes.first { $0.id == two }))
        try refuseWrites()
        model.undoDelete()
        #expect(model.storeFailure == .undo)
        model.selectedNoteID = nil
        #expect(model.undoOffer != nil)
        #expect(model.attentionLine == .storeFailure(Message.couldNotUndo), "a selection change ended a refused undo's sentence")
    }

    @Test
    func aRefusedReadsSentenceStandsThroughASelectionChange() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "kept")
        model.selectedNoteID = nil
        try exec("DROP TABLE notes")
        await line.set(.keyringReadsFail)
        await model.syncNow()
        #expect(model.attentionLine == .storeFailure(Message.couldNotRead))

        // Leaving a note asks the broken store to discard it, which has the delete's own sentence: only a selection that lands is tried.
        model.selectedNoteID = id
        #expect(model.noteStoreFailure == Message.couldNotRead, "a selection change ended a refused read's sentence")
    }

    @Test
    func aRefusedCreateSentenceEndsWithTheNextCreateThatLands() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        try refuseWrites()
        model.openNewNote()
        #expect(model.storeFailure == .create)

        try allowWrites()
        model.openNewNote()
        #expect(model.selectedNoteID != nil, "the create did not land")
        #expect(model.storeFailure == nil, "a create that landed left the refused one's sentence standing")
    }

    @Test
    func aRefusedReadSentenceEndsWithTheNextReadThatLands() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        _ = try noted(model, "kept")
        model.selectedNoteID = nil
        try exec("ALTER TABLE notes RENAME TO aside")
        await line.set(.keyringReadsFail)
        await model.syncNow()
        #expect(model.storeFailure == .read)

        try exec("ALTER TABLE aside RENAME TO notes")
        await model.syncNow()
        #expect(model.storeFailure == nil, "a read that landed left the refused one's sentence standing")
        #expect(model.notes.map(\.text) == ["kept"])
    }

    @Test
    func theSyncsAStoreRefusalsAndARefusedChangesSentenceEndWithTheSession() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "one")
        model.changePasswordFormOpened()
        try refuseWrites()
        model.selectedNoteID = nil
        model.openNewNote()
        #expect(model.attentionLine == .storeFailure(Message.couldNotCreate))
        #expect(await change(model, current: "typo", new: "pw2") == false)
        #expect(model.changeFailure == Message.wrongPassword)
        model.selectedNoteID = id
        await line.set(.keyringReadsFail)
        model.pressLock()
        try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
        #expect(model.lockPress?.failure == .noConnectionToLock)
        await line.set(.keyringReadsAnswer500)
        await model.syncNow()
        guard case .retrying(let sentence) = model.status else {
            throw DidNot("a keyring read the server refused did not leave the sync retrying: \(model.status)")
        }
        #expect(model.attentionLine == .sync(sentence, needsAction: false))

        try allowWrites()
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: "pw"))
        await line.set(.none)
        await model.syncNow()
        try await waitUntil("the unlock screen") { screen(model) == "unlock" }
        #expect(model.attentionLine == nil, "a sentence of the ended session stands in the attention line")
        #expect(model.lockPress == nil, "a refused press's line outlived its session")
        #expect(model.storeFailure == nil, "a store refusal outlived its session")
        #expect(model.changeFailure == nil, "a refused change's sentence outlived its session")

        await model.unlock(with: "pw")
        #expect(screen(model) == "ready")
        #expect(model.attentionLine == nil)
        #expect(model.changeFailure == nil)
        #expect(model.status == .idle)
    }

    @Test
    func aRefusedUndosSentenceEndsWhenItsOfferEnds() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        _ = try noted(model, "one")
        model.delete(try #require(model.selectedNote))
        try refuseWrites()
        model.undoDelete()
        #expect(model.attentionLine == .storeFailure(Message.couldNotUndo))

        try allowWrites()
        let two = try noted(model, "two")
        model.delete(try #require(model.selectedNote))
        #expect(model.undoOffer?.note.id == two)
        #expect(model.storeFailure == nil, "the refused undo's sentence outlived its offer")
        #expect(model.attentionLine == .undoOffer)
    }

    @Test
    func aFailedChangeStandsNoSentenceAtTheFormsNextOpening() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        model.changePasswordFormOpened()
        #expect(await change(model, current: "typo", new: "pw2") == false)
        #expect(model.changeFailure == Message.wrongPassword)

        model.changePasswordFormClosed()
        #expect(!model.isChangePasswordFormShown, "a closed form stood to hear the next change")
        model.changePasswordFormOpened()
        #expect(model.changeFailure == nil, "the form opened on the last attempt's sentence")
    }

    @Test
    func aChangeFailingAfterItsFormClosedStandsNoSentenceAtTheFormsNextOpening() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        await line.set(.keyringPutNeverArrives)
        await line.beforeNextKeyringPut { try await Task.sleep(for: .seconds(1)) }
        model.changePasswordFormOpened()
        let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
        try await waitUntil("the change at its PUT") { model.isChangeRunning }
        model.changePasswordFormClosed()
        #expect(await attempt.value == false)

        model.changePasswordFormOpened()
        #expect(model.changeFailure == nil, "a failure landed for a form that was gone")
    }

    @Test
    func aRefusedWriteToAnOpenCopyKeepsTheTypingAndSaysSo() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id) == .opened)
        let sealed = try #require(try stored(id)?.blob)
        try refuseWrites()

        model.saveEdit(id: id, to: "typed more")
        #expect(model.isOpen(id), "a refused write closed the copy")
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "typed more", "a refused write dropped the typing")
        #expect(model.noteStoreFailure == Message.couldNotEdit, "a refused write said nothing")
        #expect(try stored(id)?.blob == sealed)

        try allowWrites()
        model.saveEdit(id: id, to: "typed more!")
        #expect(model.noteStoreFailure == nil)
        #expect(model.editorText(for: shown) == "typed more!")
        let written = try #require(try stored(id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(written, id: id, password: "pw").text == "typed more!")
    }

    @Test
    func aKeystrokeOverACopyWhoseRowMovedKeepsARefusedEditsTypingAndItsSentence() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id) == .opened)
        let sealed = try #require(try stored(id)?.blob)
        try refuseWrites()
        model.saveEdit(id: id, to: "typed more")
        try allowWrites()
        let elsewhere = try NotesCrypto.makeLockedNote("from elsewhere", id: id, password: "pw").blob
        try #require(
            try otherConnection.replaceLockedBlobs([BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1) == [id])

        model.saveEdit(id: id, to: "typed more!")
        #expect(model.storeFailure == .edit, "a keystroke over the moved row ended the refused edit's sentence")
        #expect(model.noteStoreFailure == Message.couldNotEdit)
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "typed more", "the keystroke over the moved row took the refused typing")
        #expect(try stored(id)?.blob == elsewhere, "the keystroke over the moved row wrote")
    }

    @Test
    func aCopyIsBornOnlyWithTheBlobTheStoreHoldsAfterItsDerivation() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        // Made without an edit, so no sync of its own follows to set the detail up again.
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "secret", now: 1)
        let before = try NotesCrypto.makeLockedNote("sealed elsewhere", id: id, password: "pw").blob
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in before })
        await model.syncNow()
        try #require(model.notes.map(\.id) == [id])

        let moved = try NotesCrypto.makeLockedNote("moved meanwhile", id: id, password: "pw").blob

        // The selection reads the row in its own step; the derivation waits for the main actor, which this test holds
        // until the row has moved.
        model.selectedNoteID = id
        try #require(try otherConnection.replaceLockedBlobs([BlobChange(id: id, expected: before, blob: moved)], now: 1) == [id])

        try await waitUntil("the open of the moved row") { model.isOpen(id) }
        #expect(model.lockedDetail == nil)
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "moved meanwhile", "the copy was born with the blob read before the derivation")
    }

    @Test
    func aTypedUnlockOfARowThatMovedDuringItsDerivationOpensTheNewRow() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let before = try NotesCrypto.makeLockedNote("sealed elsewhere", id: id, password: "pw").blob
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in before })
        let model = try await relaunched()
        model.selectedNoteID = id
        try #require(model.lockedDetail?.isWorking == false, "the detail is no prompt")

        let open = Task { await model.openLockedNote(id: id, password: "pw") }
        try await waitUntil("the open working") { model.lockedDetail?.isWorking == true }
        let moved = try NotesCrypto.makeLockedNote("moved meanwhile", id: id, password: "pw").blob
        try #require(try otherConnection.replaceLockedBlobs([BlobChange(id: id, expected: before, blob: moved)], now: 1) == [id])

        #expect(await open.value == .opened)
        #expect(model.lockedDetail == nil, "the detail stands with \(model.lockedDetail?.failure?.text ?? "no sentence")")
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "moved meanwhile")
    }

    @Test
    func aRowThatCannotBeReadAgainAfterTheDerivationIsSaidNotUnlocked() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let sealed = try NotesCrypto.makeLockedNote("sealed elsewhere", id: id, password: "pw").blob
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealed })
        model.selectedNoteID = nil
        await model.syncNow()

        model.selectedNoteID = id
        try exec("DROP TABLE notes")

        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }
        #expect(model.lockedDetail?.failure == Message.couldNotUnlock, "the open ended as though the row were gone")
        #expect(!model.isOpen(id))
    }

    @Test
    func aRowThatCannotBeReadWhenTheOpenBeginsIsSaidAndTheUnlockTriesAgain() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let sealed = try NotesCrypto.makeLockedNote("sealed elsewhere", id: id, password: "pw").blob
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealed })
        model.selectedNoteID = nil
        await model.syncNow()
        try exec("ALTER TABLE notes RENAME TO aside")

        model.selectedNoteID = id
        let said = LockedDetail(noteID: id, isJustSealed: false, failure: Message.couldNotUnlock)
        #expect(model.lockedDetail == said, "a failed read of the row left the detail blank")
        #expect(!model.isOpen(id))
        #expect(model.hasVerifiedPassword, "a failed read of the row refused a password")

        try exec("ALTER TABLE aside RENAME TO notes")
        #expect(await model.openLockedNote(id: id) == .opened)
        #expect(model.lockedDetail == nil)
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "sealed elsewhere")
    }

    @Test
    func aDiscardedEmptyNoteDoesNotEndARefusedDeletesSentence() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "one")
        model.openNewNote()
        try refuseWrites()
        model.delete(try #require(model.notes.first { $0.id == id }))
        #expect(model.attentionLine == .storeFailure(Message.couldNotDelete))

        try allowWrites()
        model.selectedNoteID = nil
        #expect(model.notes.map(\.id) == [id], "the empty note was not discarded")
        #expect(
            model.attentionLine == .storeFailure(Message.couldNotDelete), "a discarded note ended the refused delete's sentence")
    }

    @Test
    func anUndoneLockedRowIsSelectedAgainWithItsLockedDetailStanding() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        model.delete(try #require(model.selectedNote))
        #expect(model.selectedNoteID == nil)

        model.undoDelete()
        #expect(model.selectedNoteID == id)
        #expect(model.notes.map(\.id) == [id])
        #expect(
            model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true), "the restored row's locked state does not stand")
    }

    @Test
    func aJustSealedNoteLeftAndSelectedAgainStaysOnTheJustSealedLook() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)

        model.selectedNoteID = nil
        model.selectedNoteID = id
        #expect(
            model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true), "the note this session sealed opened by itself")
    }

    @Test
    func aNoteSealedHereThatTheSyncBringsBackLockedByAnotherDeviceOpensByItself() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        await model.syncNow()

        let masterKey = try #require(try keychain.masterKey())
        try await api.replaceRow(id, with: NotesCrypto.encryptNote("secret", id: id, key: masterKey), updatedAt: nowMs() + 60_000)
        await model.syncNow()
        try #require(try stored(id)?.isLocked == false, "the pull did not unlock the row")
        try await api.replaceRow(
            id, with: NotesCrypto.makeLockedNote("secret", id: id, password: "pw").blob, updatedAt: nowMs() + 120_000)
        await model.syncNow()

        #expect(
            model.lockedDetail == LockedDetail(noteID: id, isJustSealed: false, isWorking: true),
            "a note another device locked again still shows the look of this session's seal")
        try await waitUntil("the open") { model.isOpen(id) }
        #expect(model.lockedDetail == nil)
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "secret")
    }

    @Test
    func aNoteSealedHereOpenedEditedAndLockedAgainStaysOnTheJustSealedLookOnceLeft() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id) == .opened)
        model.saveEdit(id: id, to: "edited")
        model.pressLock()
        #expect(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true))

        model.selectedNoteID = nil
        model.selectedNoteID = id
        #expect(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true), "the edit ended the seal here")
    }

    @Test
    func aRelockedNoteTheSessionDidNotSealStaysLockedUntilAnUnlockPressAndOpensByItselfOnceLeft() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let sealed = try NotesCrypto.makeLockedNote("sealed elsewhere", id: id, password: "pw").blob
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealed })
        model.selectedNoteID = nil
        await model.syncNow()
        model.selectedNoteID = id
        try await waitUntil("the open") { model.isOpen(id) }

        model.pressLock()
        #expect(!model.isOpen(id))
        #expect(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true), "the relock left the note on another look")
        await model.syncNow()
        #expect(!model.isOpen(id), "a sync opened a note the user locked again")
        #expect(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true))

        #expect(await model.openLockedNote(id: id) == .opened, "the Unlock press did not open the note locked again")
        #expect(model.lockedDetail == nil)
        let reopened = try #require(model.selectedNote)
        #expect(model.editorText(for: reopened) == "sealed elsewhere")

        model.pressLock()
        #expect(
            model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true), "the second relock left the note on another look")
        model.selectedNoteID = nil
        model.selectedNoteID = id
        #expect(
            model.lockedDetail == LockedDetail(noteID: id, isJustSealed: false, isWorking: true), "a relock sealed the note here")
    }

    @Test
    func aWrongPasswordTypedInTheLockSheetKeepsTheSessionsPassword() async throws {
        defer { keychain.delete() }
        let first = try await launched()
        let opened = try noted(first, "sealed in the first session")
        let plain = try noted(first, "locked through the sheet")
        first.selectedNoteID = opened
        try await locked(first, id: opened)
        let model = try await relaunched()
        model.selectedNoteID = plain
        model.pressLock()
        #expect(model.lockSheet == LockSheet(noteID: plain))

        // Through the screens a password reaches the session under a standing sheet.
        model.selectedNoteID = opened
        #expect(await model.openLockedNote(id: opened, password: "pw") == .opened)
        model.selectedNoteID = plain
        #expect(model.lockSheet == LockSheet(noteID: plain))

        await model.submitLockSheet(password: "typo")
        #expect(model.lockSheet == LockSheet(noteID: plain, isWorking: false, failure: .wrongPassword))
        #expect(model.hasVerifiedPassword, "a typo in the lock sheet dropped the session's password")
        #expect(try stored(plain)?.isLocked == false)
    }

    @Test
    func anEarlierSpellsSentenceDoesNotStandAgainWhenTheNoteBecomesLockedWhileSelected() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        model.selectedNoteID = left.id
        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }
        #expect(await model.openLockedNote(id: left.id, password: "another password 12") == .opened)
        let sealedBefore = try #require(try stored(left.id)?.blob)
        let moved = try NotesCrypto.makeLockedNote("moved elsewhere", id: left.id, password: "pw2").blob
        _ = try otherConnection.replaceLockedBlobs(
            [BlobChange(id: left.id, expected: sealedBefore, blob: moved)], now: 1)

        await model.syncNow()
        #expect(
            model.lockedDetail == LockedDetail(noteID: left.id, isJustSealed: false, isWorking: true),
            "the earlier spell's sentence stands over the locked state")
        try await waitUntil("the open") { model.isOpen(left.id) }
        #expect(model.lockedDetail == nil, "the locked state stands over the note it opened")
        let shown = try #require(model.selectedNote)
        #expect(model.editorText(for: shown) == "moved elsewhere")
    }

    @Test
    func aSheetWhoseSealRunsIgnoresADismissal() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.selectedNoteID = id
        await line.holdNextKeyringRead()
        model.pressLock()

        let submit = Task { await model.submitLockSheet(password: "pw") }
        try await waitUntil("the seal's read of the record") { await line.heldReadCount > 0 }
        #expect(model.lockSheet?.isWorking == true)
        model.lockSheetDismissed()
        #expect(model.lockSheet?.isWorking == true, "a sheet whose seal runs took a dismissal")

        await line.releaseHeldRead()
        await submit.value
        #expect(model.lockSheet == nil)
        #expect(try stored(id)?.isLocked == true)
    }

    @Test
    func aSealThatEndsAfterItsSessionEndedLandsNothingInTheNextOne() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.selectedNoteID = id

        func endSession(to password: String) async throws {
            try await api.replaceKeyring(
                with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: password))
            await model.syncNow()
            try await waitUntil("the unlock screen") { screen(model) == "unlock" }
            await model.unlock(with: password)
            try #require(screen(model) == "ready")
            model.selectedNoteID = id
        }
        // A press's task ends in its derivation's time, and nothing of it is left to read: the test waits it out.
        func releaseTheHeldRead() async throws {
            await line.releaseHeldRead()
            try await Task.sleep(for: .seconds(1))
        }

        await line.holdNextKeyringRead()
        model.pressLock()
        let submit = Task { await model.submitLockSheet(password: "pw") }
        try await waitUntil("the sheet's seal at its read") { await line.heldReadCount > 0 }
        try await endSession(to: "another password 12")
        try await releaseTheHeldRead()
        await submit.value
        #expect(model.lockSheet == nil, "a sheet's seal of the ended session opened a sheet over the new one")
        #expect(model.lockPress == nil)
        #expect(model.hasVerifiedPassword, "a sheet's seal of the ended session dropped the new session's password")
        #expect(try stored(id)?.isLocked == false, "a sheet's seal of the ended session sealed the note")

        await line.holdNextKeyringRead()
        model.pressLock()
        try await waitUntil("the first press at its read") { await line.heldReadCount > 1 }
        try await endSession(to: "a third password 12")
        await line.set(.keyringReadsFail)
        try await releaseTheHeldRead()
        #expect(model.lockPress == nil, "a press's refusal line of the ended session stands in the new one")
        #expect(model.lockSheet == nil)
        #expect(model.hasVerifiedPassword, "a press of the ended session dropped the new session's password")
        await line.set(.none)

        await line.holdNextKeyringRead()
        model.pressLock()
        try await waitUntil("the second press at its read") { await line.heldReadCount > 2 }
        try await endSession(to: "a fourth password 12")
        try await releaseTheHeldRead()
        #expect(model.lockSheet == nil, "a refused press of the ended session opened a sheet over the new one")
        #expect(model.lockPress == nil)
        #expect(model.hasVerifiedPassword, "a refused press of the ended session dropped the new session's password")
        #expect(try stored(id)?.isLocked == false, "a press of the ended session sealed the note")
    }

    @Test
    func aChangeThatEndsAfterItsSessionEndedLandsNothingInTheNextOne() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        model.changePasswordFormOpened()
        await line.holdNextKeyringRead()
        let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
        try await waitUntil("the change at its read") { await line.heldReadCount > 0 }
        try await api.replaceKeyring(
            with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: "another password 12"))
        await model.syncNow()
        try await waitUntil("the unlock screen") { screen(model) == "unlock" }
        await model.unlock(with: "another password 12")
        try #require(screen(model) == "ready")

        // Released into a server that holds no keyring: that answer starts a sync, which takes a session down.
        try await api.removeKeyring()
        await line.releaseHeldRead()
        #expect(await attempt.value == false)
        #expect(model.changeFailure == nil, "a change of the ended session left its sentence in the new one")
        try await Task.sleep(for: .seconds(1))
        #expect(screen(model) == "ready", "a change of the ended session took the new one down")
        #expect(model.hasVerifiedPassword)
    }

    @Test
    func aLaunchOnTheMacSelectsTheNewestNoteAndOnThePhoneNothing() async throws {
        defer { keychain.delete() }
        let first = try await launched()
        let older = try noted(first, "older")
        // Notes made in one millisecond share a place in the list: the list orders by the millisecond of the last edit.
        try await Task.sleep(for: .milliseconds(5))
        let newest = try noted(first, "newest")

        let model = try await relaunched(idiom: .mac)
        #expect(model.selectedNoteID == newest, "the launch selected \(model.selectedNoteID ?? "no note")")
        #expect(model.selectedNoteID != older)

        #expect(try await relaunched().selectedNoteID == nil, "the iPhone launch selected a note")
    }

    @Test
    func aDeleteOnTheMacMovesTheSelectionToTheNoteNowAtItsPlace() async throws {
        defer { keychain.delete() }
        _ = try noted(try await launched(), "first made")
        let model = try await relaunched(idiom: .mac)
        let first = try #require(model.selectedNoteID)
        try await Task.sleep(for: .milliseconds(5))
        let second = try noted(model, "second made")
        try await Task.sleep(for: .milliseconds(5))
        let third = try noted(model, "third made")
        #expect(model.selectedNoteID == third, "a new note on the Mac selects itself")

        model.selectedNoteID = second
        model.delete(try #require(model.selectedNote))
        #expect(model.selectedNoteID == first, "the note after the deleted one now stands at its place")
        model.delete(try #require(model.selectedNote))
        #expect(model.selectedNoteID == third, "the deleted note was the last: the new last one is selected")
        model.delete(try #require(model.selectedNote))
        #expect(model.selectedNoteID == nil, "the deleted note was the only one")
    }

    @Test
    func lockIsOfferedForAPlainNoteAndAnOpenCopyAndNeverForASealedOneOrDuringASeal() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        #expect(!model.isLockNoteEnabled, "Lock is offered with no note selected")
        let id = try noted(model, "secret")
        #expect(model.isLockNoteEnabled, "Lock is not offered for a plain note")

        model.pressLock()
        #expect(!model.isLockNoteEnabled, "Lock is offered while a seal is in flight")
        try await waitUntil("the seal") { model.selectedNote?.isLocked == true && model.lockPress == nil }
        #expect(!model.isLockNoteEnabled, "Lock is offered for a sealed note with no copy open")

        #expect(await model.openLockedNote(id: id) == .opened)
        #expect(model.isLockNoteEnabled, "Lock is not offered for an open copy")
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
            try otherConnection.replaceLockedBlobs([BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1) == [id])

        model.saveEdit(id: id, to: "typed over it")
        #expect(!model.isOpen(id), "the copy stayed open over a blob it was not opened from")
        #expect(try stored(id)?.blob == elsewhere, "the edit was written over the other device's blob")
        #expect(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: false, isWorking: true))
        try await waitUntil("the open of the moved row") { model.isOpen(id) }
        let reopened = try #require(model.selectedNote)
        #expect(model.editorText(for: reopened) == "from elsewhere")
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
        _ = try otherConnection.replaceLockedBlobs([BlobChange(id: replaced, expected: sealed, blob: elsewhere)], now: 1)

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
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in blob })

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
        try #require(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true))

        await model.syncNow()
        #expect(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true))
        #expect(!model.isOpen(id), "a sync opened the note this session just sealed")
    }

    @Test
    func aFinishedChangeLeavesANoteSealedHereOnTheJustSealedLook() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)

        #expect(await change(model, current: "pw", new: "pw2"))
        #expect(
            model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true), "the change opened the note this session sealed")
        #expect(!model.isOpen(id))
    }

    @Test
    func aTypoAtTheUnlockPromptIsSaidThereAndTheRightPasswordOpensTheNoteAndIsKept() async throws {
        defer { keychain.delete() }
        let first = try await launched()
        let id = try noted(first, "secret")
        try await locked(first, id: id)
        let model = try await relaunched()
        model.selectedNoteID = id
        try #require(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: false))

        #expect(await model.openLockedNote(id: id, password: "typo") == .failed(.wrongPassword))
        #expect(model.lockedDetail == LockedDetail(noteID: id, isJustSealed: false, isWorking: false, failure: .wrongPassword))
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
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))
        model.pressLock()
        try await waitUntil("the lock sheet") { model.lockSheet != nil }
        model.delete(try #require(model.notes.first(where: { $0.id == deleted })))
        try #require(model.undoOffer != nil)
        try #require(model.isOpen(opened))
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: "pw"))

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
        await change(model, current: "pw", new: "pw2")
        try #require(model.hasPendingCommit)
        try allowWrites()
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: "pw3"))

        await model.syncNow()
        try await waitUntil("the unlock screen") { screen(model) == "unlock" }
        #expect(!model.hasPendingCommit, "a commit of the old session is kept for the next one")
    }

    @Test
    func aChangeWithNoKeyringOnTheServerEndsTheFormAndSetupFollows() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        try await api.removeKeyring()

        #expect(await change(model, current: "pw", new: "pw2"), "the form stayed over a screen that is going away")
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
        await line.beforeNextKeyringPut { try await api.replaceKeyring(with: theirs) }

        #expect(await change(model, current: "pw", new: "pw2") == false)
        #expect(model.changeFailure == .changedElsewhere)
        #expect(!model.hasVerifiedPassword, "the password another device replaced is still kept for the session")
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

        #expect(await change(model, current: "pw", new: "pw2"))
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

        #expect(await change(model, current: "pw", new: "pw2") == false)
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

        #expect(await change(model, current: "pw", new: "pw2"))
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
        #expect(await change(model, current: "pw", new: "pw2"))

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
        await change(model, current: "pw", new: "pw2")
        try #require(model.hasPendingCommit)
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
        await line.beforeNextKeyringPut {
            _ = try otherConnection.sealPlainNote(id: arriving, now: 1) { _ in sealedElsewhere }
        }

        #expect(await change(model, current: "pw", new: "pw2"))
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
        try #require(await api.row(uploaded) != nil, "the row never reached the server")
        let neverUploaded = try noted(model, "never uploaded")
        try await locked(model, id: neverUploaded)
        try #require(await api.row(neverUploaded) == nil, "the row reached the server")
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
        #expect(model.focusRequest?.noteID == id, "New Note asked for no focus on the note it created")

        model.selectedNoteID = nil
        #expect(model.focusRequest == nil, "the focus request outlived its note's selection")
    }

    @Test
    func newNoteClearsTheSearchAndReturnsFromThePreviewToTheEditor() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        model.searchQuery = "one"
        model.showsPreview = true

        model.openNewNote()
        #expect(model.searchQuery == "", "the search would filter the new note out")
        #expect(!model.showsPreview, "the new note opened in the preview")
    }

    @Test
    func aSelectionChangeReturnsFromThePreviewToTheEditor() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let one = try noted(model, "one")
        _ = try noted(model, "two")
        model.showsPreview = true

        model.selectedNoteID = one
        #expect(!model.showsPreview, "the next note opened in the preview")
        model.showsPreview = true
        model.selectedNoteID = nil
        #expect(!model.showsPreview, "the preview outlived the selection")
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
        let changesRead = await line.changesReads
        #expect(screen(second.model) == "unlock")
        #expect(second.model.unlockPrompt == .unlockFirstDevicePrompt)

        await second.model.syncNow()
        #expect(screen(second.model) == "unlock")
        #expect(second.model.unlockPrompt == .unlockFirstDevicePrompt, "a sync on the unlock screen changed its prompt")
        #expect(
            await line.changesReads == changesRead, "a sync on the unlock screen asked the server for changes")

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
        guard case .key = saved else { throw DidNot("setup kept no key in the Keychain: \(saved)") }
        let failing = MasterKeychain(
            service: keychain.service, add: MasterKeychain.systemAdd, copy: { _, _ in errSecInteractionNotAllowed })
        let model = try openModel(keychain: failing)

        await model.start()
        #expect(screen(model) == "unlock")
        #expect(model.unlockPrompt == .unlockPasswordPrompt)
        #expect(model.actionError == .unlockKeychainUnreadable)
        #expect(keychain.read() == saved, "the launch's failed read touched the Keychain item")
    }

    @Test
    func theUnlockScreenOfAnUnreadableKeychainReadsItAgainWhenTheAppBecomesActive() async throws {
        defer { keychain.delete() }
        _ = try await launched()
        let readable = OSAllocatedUnfairLock(initialState: false)
        let flaky = MasterKeychain(
            service: keychain.service, add: MasterKeychain.systemAdd,
            copy: { query, result in
                readable.withLock { $0 } ? MasterKeychain.systemCopy(query, &result) : errSecInteractionNotAllowed
            })
        let model = try openModel(keychain: flaky)
        await model.start()
        #expect(screen(model) == "unlock")

        model.appBecameActive()
        try await Task.sleep(for: .milliseconds(100))
        #expect(screen(model) == "unlock", "a Keychain still locked left the unlock screen")
        #expect(model.actionError == .unlockKeychainUnreadable)

        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "typed before the relaunch", now: 1)
        readable.withLock { $0 = true }
        model.appBecameActive()
        try await waitUntil("the notes screen") { screen(model) == "ready" }
        #expect(!model.hasVerifiedPassword, "the key read back holds no password")
        try await waitUntil("the sync the key read back started") { await api.row(id) != nil }
    }

    @Test
    func aLaunchThatCannotReachTheServerSaysSoUntilARecheckDoes() async throws {
        await line.set(.keyringReadsFail)
        let model = try openModel(keychain: keychain)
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
        let model = try openModel(keychain: keychain)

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
    func aSameSelectionAssignedAgainIsNoLeave() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "typed")
        try #require(model.focusRequest?.noteID == id, "New Note asked for no focus")

        model.selectedNoteID = id
        #expect(model.focusRequest?.noteID == id, "assigning the selection again took the focus request")
    }

    @Test
    func aRefusedEditsSentenceStandsUnderTheNoteAndLeavesTheAttentionLineToTheOffer() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let open = try noted(model, "open")
        let gone = try noted(model, "gone")
        model.selectedNoteID = open
        model.delete(try #require(model.notes.first { $0.id == gone }))
        try #require(model.undoOffer != nil, "the delete offered no undo")
        try refuseWrites()

        model.saveEdit(id: open, to: "typed more")
        #expect(model.noteStoreFailure == Message.couldNotEdit)
        #expect(model.attentionLine == .undoOffer, "the refused edit's sentence stood in the attention line under its own note")
    }

    @Test
    func aSetupWhoseRecheckCannotReachTheServerSaysSo() async throws {
        defer { keychain.delete() }
        _ = try await launched()
        let second = try device("second")
        defer { second.keychain.delete() }
        await line.set(.keyringReadsFail)

        await second.model.beginSetup(password: "pw")
        #expect(screen(second.model) == "noConnection", "the setup ended on \(screen(second.model))")
    }

    @Test
    func aSetupThatLandsSaysNothingOfTheAttemptThatFailed() async throws {
        defer { keychain.delete() }
        await line.set(.keyringPutNeverArrives)
        let model = try openModel(keychain: keychain)
        await model.beginSetup(password: "pw")
        try #require(model.actionError == .noConnection, "the failed setup said something else")

        await line.set(.none)
        await model.beginSetup(password: "pw")
        #expect(screen(model) == "ready")
        #expect(model.actionError == nil, "a setup that landed kept the last attempt's sentence")
    }

    @Test
    func aSessionOpenedByUnlockSealsWithThePasswordItWasUnlockedWith() async throws {
        defer { keychain.delete() }
        let first = try await launched()
        let id = try noted(first, "secret")
        await first.syncNow()
        let second = try device("second")
        defer { second.keychain.delete() }
        await second.model.start()
        await second.model.unlock(with: "pw")
        try #require(screen(second.model) == "ready", "the second device ended on \(screen(second.model))")
        second.model.selectedNoteID = id

        second.model.pressLock()
        try await waitUntil("the seal") {
            second.model.selectedNote?.isLocked == true || second.model.lockSheet != nil
        }
        #expect(second.model.lockSheet == nil, "the session unlocked with a password asked for one to seal with")
    }

    @Test
    func aChangePressedWhileOneRunsStartsNothing() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        await line.holdNextKeyringRead()
        let first = Task { await model.changePassword(current: "pw", new: "pw2") }
        try await waitUntil("the change at its read") { await line.heldReadCount > 0 }

        #expect(
            await model.changePassword(current: "pw", new: "pw3") == false, "a second change ran during the first")
        await line.releaseHeldRead()
        #expect(await first.value)
        let blob = try #require(try stored(id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw2").text == "secret")
    }

    @Test
    func aChangeOfASessionThatEndedWhileItsKeyringWasSentLandsNothingInTheNextOne() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        await line.holdNextKeyringPutAnswer()
        let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
        try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
        try await endSession(of: model, unlockedBy: "another password 12")

        await line.releaseHeldPut()
        #expect(await attempt.value == false)
        #expect(model.leftNotes.isEmpty, "a change of the ended session named a note in the new one")
        let blob = try #require(try stored(id)?.blob)
        #expect(
            try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw").text == "secret",
            "a change of the ended session re-wrapped the note")
    }

    @Test
    func aLockedRowThisBuildCannotReadIsLeftAndNamedAndTheChangeGoesThrough() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let future = try noted(model, "from a newer build")
        let unreadable = try rowLockedByALaterBuild(future, text: "from a newer build")
        let id = try noted(model, "secret")
        try await locked(model, id: id)

        #expect(await change(model, current: "pw", new: "pw2"))
        #expect(model.leftNotes.map(\.id) == [future], "the row this build cannot read is not named")
        #expect(try stored(future)?.blob == unreadable, "the row this build cannot read was written")
        let moved = try #require(try stored(id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(moved, id: id, password: "pw2").text == "secret")
    }

    @Test
    func aChangeMovesTheRowTheStoreHoldsNotTheTextOfACopysEarlierBlob() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "typed here")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id) == .opened)
        let sealed = try #require(try stored(id)?.blob)
        let elsewhere = try NotesCrypto.makeLockedNote("edited elsewhere", id: id, password: "pw").blob
        try #require(
            try otherConnection.replaceLockedBlobs(
                [BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1) == [id])

        #expect(await change(model, current: "pw", new: "pw2"))
        let moved = try #require(try stored(id)?.blob)
        #expect(
            try NotesCrypto.unlockLockedNote(moved, id: id, password: "pw2").text == "edited elsewhere",
            "the change sealed a stale copy's text over another device's edit")
    }

    @Test
    func aChangeThatMovesANoteEndsTheSentenceOfAnEarlierAttemptOnIt() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id, password: "typo") == .failed(.wrongPassword))
        try #require(model.lockedDetail?.failure == .wrongPassword, "the typo left no sentence")

        #expect(await change(model, current: "pw", new: "pw2"))
        #expect(
            model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true),
            "a change that moved the note kept the earlier attempt's sentence")
    }

    @Test
    func aFinishedChangeLeavesANoteSealedMeanwhileOnTheJustSealedLook() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")

        #expect(try await changeSealingMeanwhile(model))
        model.selectedNoteID = nil
        model.selectedNoteID = id
        #expect(
            model.lockedDetail == LockedDetail(noteID: id, isJustSealed: true),
            "the change left the note this session sealed meanwhile to open by itself")
    }

    @Test
    func aSettleWriteThatLandsNamesNoNote() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        _ = try noted(model, "secret")

        #expect(try await changeSealingMeanwhile(model))
        #expect(model.leftNotes.isEmpty, "the settle's write that landed named the note as left")
        #expect(model.attentionLine == nil)
    }

    @Test
    func aSettleWriteStopsOnceTheSessionEnded() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        var arriving: [String] = []
        for n in 1...5 {
            arriving.append(try noted(model, "arrives \(n)"))
        }
        await line.holdNextKeyringPutAnswer()
        let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
        try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
        for row in arriving {
            let sealed = try NotesCrypto.makeLockedNote("arrives", id: row, password: "pw").blob
            try #require(try otherConnection.sealPlainNote(id: row, now: 1) { _ in sealed })
        }
        try await api.replaceKeyring(
            with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: "another password 12"))

        await line.releaseHeldPut()
        await model.syncNow()
        #expect(await attempt.value == false)
        var underOld = 0
        for row in arriving {
            let blob = try #require(try stored(row)?.blob)
            do {
                _ = try NotesCrypto.unlockLockedNote(blob, id: row, password: "pw")
                underOld += 1
            } catch NotesCrypto.Error.authenticationFailed {}
        }
        #expect(underOld > 0, "the settle re-wrapped every arriving row after its session ended")
    }

    @Test
    func aDiscardedEmptyNoteIsPushedWithoutAFurtherKeystroke() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "typed", now: 1)
        await model.syncNow()
        try otherConnection.setText(id: id, text: "", now: nowMs())
        await model.syncNow()
        model.selectedNoteID = id

        model.selectedNoteID = nil
        try await waitUntil("the tombstone's push") { await api.row(id)?.isDeleted == true }
    }

    @Test
    func aDiscardTheStoreRefusedSaysCouldNotDelete() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        model.openNewNote()
        try refuseWrites()

        model.selectedNoteID = nil
        #expect(model.storeFailure == .delete, "a discard the store refused said nothing")
        #expect(model.attentionLine == .storeFailure(Message.couldNotDelete))
    }

    @Test
    func aSecondLockPressDuringASheetsSealLeavesTheSheetWorking() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.selectedNoteID = id
        await line.holdNextKeyringRead()
        model.pressLock()
        let submit = Task { await model.submitLockSheet(password: "pw") }
        try await waitUntil("the sheet's seal at its read") { await line.heldReadCount > 0 }

        model.pressLock()
        #expect(
            model.lockSheet == LockSheet(noteID: id, isWorking: true),
            "a second Lock press took the sheet's running seal for idle")
        await line.releaseHeldRead()
        await submit.value
        #expect(model.lockSheet == nil)
        #expect(try stored(id)?.isLocked == true)
    }

    @Test
    func aSealTheStoreRefusedSaysCouldNotLock() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try refuseWrites()

        model.pressLock()
        try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
        #expect(
            model.lockPress == LockPress(noteID: id, isWorking: false, failure: .couldNotLock),
            "a seal the store refused said nothing")
        #expect(try stored(id)?.text == "secret")
    }

    @Test
    func aSealIsPushedWithoutAFurtherKeystroke() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "secret", now: 1)
        await model.syncNow()
        let plain = try #require(await api.row(id)?.blob, "the note never reached the server")
        model.selectedNoteID = id
        try await locked(model, id: id)

        try await waitUntil("the seal's push") { await api.row(id)?.blob != plain }
    }

    @Test
    func anEditIsPushedWithNoFurtherKeystroke() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "typed")
        #expect(await api.row(id) == nil, "the keystroke was pushed at once")

        try await waitUntil("the edit's push") { await api.row(id) != nil }
    }

    @Test
    func anEditsSyncRestartsWithEachKeystroke() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "typed")
        try await Task.sleep(for: .milliseconds(1_200))
        model.saveEdit(id: id, to: "typed more")
        try await Task.sleep(for: .milliseconds(1_400))

        #expect(await api.row(id) == nil, "the first keystroke's sync ran though a later keystroke came")
        try await waitUntil("the last keystroke's push") { await api.row(id) != nil }
    }

    @Test
    func aKeystrokeOnARowDeletedMeanwhileIsNoRefusedEdit() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "typed")
        _ = try otherConnection.deleteNote(id: id, now: nowMs())

        model.saveEdit(id: id, to: "typed more")
        #expect(model.storeFailure == nil, "a keystroke on a deleted row was refused")
        #expect(model.notes.isEmpty)
    }

    @Test
    func aNoteWithAnOpenCopyGetsNoLockedDetail() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id) == .opened)

        model.selectedNoteID = nil
        model.selectedNoteID = id
        #expect(model.isOpen(id), "leaving the note and selecting it again closed its copy")
        #expect(model.lockedDetail == nil, "a note with an open copy got the locked detail")
    }

    @Test
    func anUnlockPressWithNoPasswordForTheSessionSaysNothing() async throws {
        defer { keychain.delete() }
        let first = try await launched()
        let id = try noted(first, "secret")
        try await locked(first, id: id)
        let model = try await relaunched()
        model.selectedNoteID = id
        try #require(model.lockedDetail?.isJustSealed == false, "the new session kept the last one's seal")

        #expect(await model.openLockedNote(id: id) == .gone, "an Unlock press with no password ended as a failure")
    }

    @Test
    func anUnlockPressForANoteThatIsNotSelectedOpensNothing() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)

        #expect(
            await model.openLockedNote(id: left.id, password: "another password 12") == .gone,
            "an Unlock press opened a note that is not selected")
        #expect(!model.isOpen(left.id))
    }

    @Test
    func anOpenThatBeginsTakesTheLastAttemptsSentenceAway() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id, password: "typo") == .failed(.wrongPassword))
        try #require(model.lockedDetail?.failure == .wrongPassword, "the typo left no sentence")

        let open = Task { await model.openLockedNote(id: id, password: "pw") }
        try await waitUntil("the open working") { model.lockedDetail?.isWorking == true }
        #expect(model.lockedDetail?.failure == nil, "the last attempt's sentence stands while the open works")
        #expect(await open.value == .opened)
    }

    @Test
    func anUnlockPressOnANoteWhoseRowIsGoneSaysNothing() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        _ = try otherConnection.deleteNote(id: id, now: nowMs())

        #expect(await model.openLockedNote(id: id) == .gone, "a note whose row is gone was said not unlocked")
        #expect(model.lockedDetail?.failure == nil, "a note whose row is gone was given a sentence")
    }

    @Test
    func aBlobThisBuildCannotReadIsSaidUnreadableUnderTheSessionsPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "from a newer build")
        _ = try rowLockedByALaterBuild(id, text: "from a newer build")
        model.selectedNoteID = nil
        model.selectedNoteID = id

        try await waitUntil("the open's failure") { model.lockedDetail?.failure != nil }
        #expect(
            model.lockedDetail?.failure == Message.unlockNoteUnreadable,
            "a blob this build cannot read was taken for a wrong password")
        #expect(!model.isOpen(id))
    }

    @Test
    func aRefusedDeleteSentenceEndsWithTheNextDeleteThatLands() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let one = try noted(model, "one")
        let two = try noted(model, "two")
        try refuseWrites()
        model.delete(try #require(model.notes.first { $0.id == one }))
        try #require(model.storeFailure == .delete, "the delete was not refused")

        try allowWrites()
        model.delete(try #require(model.notes.first { $0.id == two }))
        #expect(model.storeFailure == nil, "a delete that landed left the refused one's sentence standing")
        #expect(model.attentionLine == .undoOffer)
    }

    @Test
    func aDeleteIsPushedWithoutAFurtherKeystroke() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "secret", now: 1)
        await model.syncNow()
        try #require(await api.row(id) != nil, "the note never reached the server")

        model.delete(try #require(model.notes.first))
        try await waitUntil("the delete's push") { await api.row(id)?.isDeleted == true }
    }

    @Test
    func anUndoIsPushedWithoutAFurtherKeystroke() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "secret", now: 1)
        await model.syncNow()
        model.delete(try #require(model.notes.first))
        try await waitUntil("the delete's push") { await api.row(id)?.isDeleted == true }

        model.undoDelete()
        try await waitUntil("the undo's push") { await api.row(id)?.isDeleted == false }
    }

    @Test
    func aSecondDeletesOfferOutlivesTheFirstDeletesTimer() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let one = try noted(model, "one")
        model.delete(try #require(model.notes.first { $0.id == one }))
        let two = try noted(model, "two")
        model.delete(try #require(model.notes.first { $0.id == two }))
        // The first delete's cancelled timer ends the moment the main actor is free: nothing shows it but time.
        try await Task.sleep(for: .milliseconds(200))

        #expect(model.undoOffer?.note.id == two, "the first delete's timer ended the second offer")
    }

    @Test
    func aNewOffersFiveSecondsStartAtItsOwnDelete() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        _ = try noted(model, "one")
        model.delete(try #require(model.selectedNote))
        let first = ContinuousClock.now
        try await Task.sleep(for: .seconds(2))
        let two = try noted(model, "two")
        model.delete(try #require(model.selectedNote))
        try #require(model.undoOffer?.note.id == two, "the second delete offered no undo")
        try await Task.sleep(until: first + .milliseconds(5_500), clock: .continuous)

        #expect(model.undoOffer?.note.id == two, "the first delete's timer ended the second offer")
    }

    @Test
    func anEndedSessionsUndoTimerEndsNoOfferOfTheNextOne() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        _ = try noted(model, "one")
        model.delete(try #require(model.selectedNote))
        let deleted = ContinuousClock.now
        try await endSession(of: model, unlockedBy: "another password 12")
        // The ended session's offer would end five seconds after its delete, with the next one a second old.
        try await Task.sleep(for: .seconds(2))
        let two = try noted(model, "two")
        model.delete(try #require(model.selectedNote))
        try #require(model.undoOffer?.note.id == two, "the second delete offered no undo")
        try await Task.sleep(until: deleted + .milliseconds(5_700), clock: .continuous)

        #expect(model.undoOffer != nil, "the ended session's timer ended the new session's offer")
    }

    @Test
    func becomingActiveOnTheNotesSyncs() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "typed meanwhile", now: 1)

        model.appBecameActive()
        try await waitUntil("the sync that becoming active started") { await api.row(id) != nil }
    }

    @Test
    func becomingActiveWithNoConnectionRechecksTheServer() async throws {
        defer { keychain.delete() }
        await line.set(.keyringReadsFail)
        let model = try openModel(keychain: keychain)
        await model.start()
        try #require(screen(model) == "noConnection")
        await line.set(.none)

        model.appBecameActive()
        try await waitUntil("the recheck") { screen(model) == "setup" }
    }

    @Test
    func aCopyWhoseRowCannotBeReadIsClosedByTheSync() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        #expect(await model.openLockedNote(id: id) == .opened)
        try exec("DROP TABLE notes")

        await model.syncNow()
        #expect(!model.isOpen(id), "a copy whose row cannot be read stayed open")
    }

    @Test
    func aLeftNoteTheSelectionOpensSaysItWasLockedWithAnotherPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        model.selectedNoteID = nil
        model.selectedNoteID = left.id

        try await waitUntil("the open's refusal") { model.lockedDetail?.failure != nil }
        #expect(
            model.lockedDetail?.failure == Message.lockedWithAnotherPassword,
            "the open with the session's password ended on \(model.lockedDetail?.failure?.text ?? "no sentence")")
        #expect(model.lockedDetail?.asksForPassword == true, "the detail did not ask for the password it was locked with")
    }

    @Test(arguments: [
        (Message.noConnection, "Notes can't reach the server. Connect to your tailnet and try again."),
        (Message.noConnectionScreen, "Connect to your tailnet. Notes will keep trying."),
        (Message.wrongPassword, "That password is incorrect. Try again."),
        (Message.couldNotSetUp, "Notes couldn't set your password. Try again."),
        (Message.couldNotChangePassword, "Notes couldn't change the password. Try again."),
        (Message.couldNotLock, "Notes couldn't lock the note. Try again."),
        (Message.couldNotUnlock, "Notes couldn't unlock the note. Try again."),
        (Message.noConnectionToLock, "Notes can't reach the server to lock this note. Connect to your tailnet and try again."),
        (
            Message.keyringUnusable,
            "The server's password record is damaged. Notes can't sync, lock, unlock or change a password until it is repaired."
        ),
        (Message.changedElsewhere, "Your password was changed on another device. Enter that password to continue."),
        (
            Message.lockedWithAnotherPassword,
            "This note wasn't locked with your current password. Enter the password it was locked with."
        ),
        (
            Message.changeNotFinished,
            "Notes changed the password on the server, but couldn't update the locked notes on this device. They still open with your old password. Notes will keep trying."
        ),
        (Message.unlockKeychainUnreadable, "Notes can't read its key in the Keychain. Unlock the device. Notes will try again."),
        (
            Message.unlockNoteUnreadable,
            "This note was locked by a newer version of Notes. Update Notes on this device to open it."
        ),
        (Message.unlockFirstDevicePrompt, "Enter the password you created on your other device."),
        (Message.unlockPasswordPrompt, "Enter your password."),
        (Message.couldNotEdit, "Notes couldn't save this change. Your next change saves the note."),
        (Message.couldNotCreate, "Notes couldn't create a note. Try again."),
        (Message.couldNotDelete, "Notes couldn't delete the note. Try again."),
        (Message.couldNotUndo, "Notes couldn't undo the delete. Try again."),
        (Message.couldNotRead, "Notes couldn't load your notes. It will try again."),
        (Message.cantOpenNotes, "Can't Open Notes"),
        (
            Message.cantOpenNotesDetail,
            "Notes can't open its notes on this device. Restart the device, then try again. Notes that finished syncing are safe on the server."
        ),
        (Message.tryAgain, "Try Again"),
        (Message.lockedNote, "Locked Note"),
        (Message.changePasswordNeedsSetup, "Notes has no password yet. Create one in the Notes window."),
        (Message.changePasswordNeedsUnlock, "Unlock Notes in its window to change the password."),
        (
            Message.changePasswordNeedsConnection,
            "Notes can't reach the server. Connect to your tailnet to change the password."
        ),
    ])
    func theScreensSentencesAreByteExact(message: Message, sentence: String) {
        #expect(message.text == sentence)
    }

    enum LockedNoteKeyring {
        case unreachable
        case sayingNothing
        case damaged
    }

    private func rowLockedByALaterBuild(_ id: String, text: String) throws -> Data {
        let sealed = try NotesCrypto.makeLockedNote(text, id: id, password: "pw").blob
        let sealedByStore = try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealed }
        guard sealedByStore else { throw DidNot("the store did not seal the row") }
        let unreadable = sealed.prefix(60)
        try exec("UPDATE notes SET blob = X'\(unreadable.map { String(format: "%02x", $0) }.joined())' WHERE id = '\(id)'")
        return unreadable
    }

    private func changeSealingMeanwhile(_ model: AppModel) async throws -> Bool {
        await line.holdNextKeyringPut()
        let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
        try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
        model.pressLock()
        try await waitUntil("the seal meanwhile") { model.selectedNote?.isLocked == true && model.lockPress == nil }
        await line.releaseHeldPut()
        return await attempt.value
    }

    private func endSession(of model: AppModel, unlockedBy password: String) async throws {
        try await api.replaceKeyring(
            with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: password))
        await model.syncNow()
        try await waitUntil("the unlock screen") { screen(model) == "unlock" }
        await model.unlock(with: password)
        guard case .ready = model.phase else { throw DidNot("the unlock with the new password ended on \(screen(model))") }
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
    private var readsHeld = false
    private var heldReads = 0
    private var readGoesOn: CheckedContinuation<Void, Never>?
    private var changesAsked = 0
    private var putsHeld = false
    private var putAnswersHeld = false
    private var heldPuts = 0
    private var putGoesOn: CheckedContinuation<Void, Never>?

    init(to server: FakeServerAPI) {
        self.server = server
    }

    func set(_ fault: Fault) {
        self.fault = fault
    }

    func beforeNextKeyringPut(_ act: @escaping @Sendable () async throws -> Void) {
        beforeKeyringPut = act
    }

    func holdNextKeyringRead() {
        readsHeld = true
    }

    var heldReadCount: Int {
        heldReads
    }

    func releaseHeldRead() {
        readsHeld = false
        readGoesOn?.resume()
        readGoesOn = nil
    }

    func holdNextKeyringPut() {
        putsHeld = true
    }

    func holdNextKeyringPutAnswer() {
        putAnswersHeld = true
    }

    var heldPutCount: Int {
        heldPuts
    }

    func releaseHeldPut() {
        putsHeld = false
        putAnswersHeld = false
        putGoesOn?.resume()
        putGoesOn = nil
    }

    var changesReads: Int {
        changesAsked
    }

    func changes(since: Int) async throws -> ChangesResponse {
        changesAsked += 1
        return try await server.changes(since: since)
    }

    func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome {
        try await server.putNote(id: id, baseVersion: baseVersion, content: content)
    }

    func keyring() async throws -> KeyringState {
        if readsHeld {
            readsHeld = false
            heldReads += 1
            await withCheckedContinuation { readGoesOn = $0 }
        }
        switch fault {
        case .keyringReadsFail:
            throw NotesAPIError.network
        case .keyringReadsAnswer500:
            throw NotesAPIError.serverError(500)
        case .none, .keyringPutNeverArrives, .keyringPutAnswerIsLost:
            break
        }
        return try await server.keyring()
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
            break
        }
        if putsHeld {
            putsHeld = false
            heldPuts += 1
            await withCheckedContinuation { putGoesOn = $0 }
        }
        let answer = try await server.putKeyring(baseVersion: baseVersion, blob: blob)
        if putAnswersHeld {
            putAnswersHeld = false
            heldPuts += 1
            await withCheckedContinuation { putGoesOn = $0 }
        }
        return answer
    }
}
