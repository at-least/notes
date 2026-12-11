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

    @Test func theFakeServerRefusesANoteIDTheServerRefuses() async throws {
        let id = "0B79EC50-1111-4FBD-8654-4566A6B1A111"
        await #expect(throws: NotesAPIError.badRequest) {
            try await api.putNote(id: id, baseVersion: 0, content: .live(Data([1])))
        }
        #expect(await api.row(id) == nil, "the fake stored a row under \(id)")
    }

    @Test func theFakeServerAppliesScriptedEditsInTheOrderOfTheirIDs() async throws {
        keychain.save(SymmetricKey(size: .bits256))
        defer { keychain.delete() }
        let ids = (0..<8).map { String(format: "%08x-0000-4000-8000-000000000000", $0) }
        var notes: [String: Any] = [:]
        for (index, id) in ids.enumerated() {
            notes[id] = ["version": 1, "seq": index + 1, "deleted": false, "blob": "AQ==", "updatedAt": 1]
        }
        let state: [String: Any] = [
            "notes": notes, "keyringVersion": 0, "nextSeq": ids.count, "holdKeyringRead": false,
            "holdKeyringPut": false, "edits": Dictionary(uniqueKeysWithValues: ids.map { ($0, "edited") }),
        ]
        try JSONSerialization.data(withJSONObject: state).write(to: directory.appendingPathComponent("fake-server.json"))

        let edited = try await api.changes(since: ids.count)
        #expect(edited.notes.map(\.id) == ids, "the scripted edits took their seqs in another order than their ids'")
    }

    private struct DidNot: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// Short enough that a test of a timer waits a second, not five.
    private static let shortWaits = Waits(
        launchFloor: .zero, syncDelay: .seconds(1), undoOffer: .seconds(1), recheck: .milliseconds(100))

    private func launched(password: String = "pw", waits: Waits = .standard) async throws -> AppModel {
        let model = try openModel(keychain: keychain, waits: waits)
        await model.start()
        await model.beginSetup(password: password)
        guard screen(model) == "ready" else {
            throw DidNot("the setup ended on \(screen(model)): \(formFailure(model)?.text ?? "no sentence")")
        }
        return model
    }

    private func relaunched(idiom: Idiom = .phone) async throws -> AppModel {
        let model = try openModel(keychain: keychain, idiom: idiom)
        await model.start()
        guard screen(model) == "ready" else { throw DidNot("the relaunch ended on \(screen(model))") }
        return model
    }

    /// The caller deletes the Keychain item.
    private func device(_ name: String) throws -> (model: AppModel, keychain: MasterKeychain) {
        let keychain = MasterKeychain(tempStoreSuffix: ".tests." + UUID().uuidString)
        return (try openModel(keychain: keychain, in: name), keychain)
    }

    private func openModel(
        keychain: MasterKeychain, idiom: Idiom = .phone, in folder: String? = nil, waits: Waits = .standard
    ) throws -> AppModel {
        let storeFolder = folder.map { directory.appendingPathComponent($0) } ?? directory
        try FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        return AppModel(
            api: line, store: try LocalStore(path: storeFolder.appendingPathComponent("notes.sqlite")),
            keychain: keychain, idiom: idiom, waits: waits)
    }

    private func screen(_ model: AppModel) -> String {
        switch model.route {
        case .launching: "launching"
        case .noConnection: "noConnection"
        case .setup: "setup"
        case .unlock: "unlock"
        case .notes: "ready"
        case .ending: "ending"
        }
    }

    private func unlockPrompt(_ model: AppModel) -> Message? {
        guard case .unlock(let prompt, _, _) = model.route else { return nil }
        return prompt.prompt
    }

    /// The setup or unlock form's red line.
    private func formFailure(_ model: AppModel) -> Message? {
        switch model.route {
        case .setup(let form), .unlock(_, _, let form):
            return form.failure
        case .launching, .noConnection, .notes, .ending:
            return nil
        }
    }

    private func noted(_ model: AppModel, _ text: String) throws -> String {
        model.openNewNote()
        guard let id = model.selectedNoteID else { throw DidNot("New Note selected nothing to type into") }
        model.saveEdit(id: id, to: text)
        return id
    }

    /// True when the change ended by closing its form.
    @discardableResult
    private func change(_ model: AppModel, current: String, new: String) async -> Bool {
        model.openChangeForm()
        await model.changePassword(current: current, new: new)
        return model.changeForm?.isShown == false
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
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "typed more")
        #expect(model.noteStoreFailure == Message.couldNotEdit)
        #expect(try stored(id)?.text == "typed", "the refused write landed")

        try allowWrites()
        model.saveEdit(id: id, to: "typed more!")
        #expect(model.storeFailure == nil)
        #expect(try stored(id)?.text == "typed more!")
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "typed more!", "the refused typing is shown over the write that landed")

        model.saveEdit(id: id, to: "kept on screen")
        try refuseWrites()
        model.saveEdit(id: id, to: "kept on screen, refused")
        model.select(nil)
        model.select(id)
        #expect(model.noteStoreFailure == nil)
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "kept on screen")
    }

    @Test
    func aKeystrokeOverANoteLockedMeanwhileShowsTheLockAndKeepsARefusedEditsSentence() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "typed")
        try refuseWrites()
        model.saveEdit(id: id, to: "typed more")
        try allowWrites()
        let sealed = try NotesCrypto.sealLockedNote("typed", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealed })

        model.saveEdit(id: id, to: "typed more!")
        #expect(model.noteStoreFailure == Message.couldNotEdit, "a keystroke over the lock ended the refused edit's sentence")
        _ = try #require(model.selectedNote)
        #expect(model.detail?.lockedLine != nil, "the note locked meanwhile is shown in an editor")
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
        model.select(nil)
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
            now: millisecondsSince1970,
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
            now: millisecondsSince1970,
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
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        model.saveEdit(id: id, to: "edited")
        let edited = try #require(try stored(id))

        model.pressLock()
        #expect(!model.isOpen(id))
        #expect(model.detail == .lockedLook(LockedLine()))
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
            guard try otherConnection.setText(id: id, text: text, now: millisecondsSince1970()) else { break }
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
        guard screen(model) == "unlock" else { throw DidNot("the stale key did not bring the unlock screen up") }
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
        let blob = try NotesCrypto.sealLockedNote("secret", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in blob })

        model.saveEdit(id: id, to: "secret, typed over the lock")
        let row = try #require(try stored(id))
        #expect(row.blob == blob)
        #expect(row.text == nil)
        #expect(model.storeFailure == nil)
        #expect(model.selectedNote?.isLocked == true, "the screen still shows the note as plain")
        #expect(model.detail == .opening(LockedLine(isWorking: true)))
    }

    @Test
    func aLockedNoteThatDoesNotOpenUnderTheCurrentPasswordIsLeftAndNamedAndTheChangeGoesThrough() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let stubborn = try noted(model, "sealed elsewhere")
        let sealedElsewhere = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: stubborn, password: "another password 12"))
        try #require(try otherConnection.sealPlainNote(id: stubborn, now: 1) { _ in sealedElsewhere })
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let left = try #require(try stored(stubborn))

        #expect(await change(model, current: "pw", new: "pw2"))
        #expect(model.changeForm?.failure == nil, "the change ended and the form has something to say")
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

        let sealedUnder = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: left.id, password: "pw3"))
        let sealedBefore = try #require(try stored(left.id)?.blob)
        _ = try otherConnection.replaceLockedBlobs(
            [BlobChange(id: left.id, expected: sealedBefore, blob: sealedUnder)], now: left.updatedAt)
        #expect(await change(model, current: "pw3", new: "pw4"))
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

        let editedElsewhere = try NotesCrypto.sealLockedNote(
            "edited elsewhere", key: NotesCrypto.makeLockedNoteKey(id: left.id, password: "another password 12"))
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
        let sealedElsewhere = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: stubborn, password: "another password 12"))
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
        #expect(model.changeForm?.failure == nil, "the form was given the kept commit's sentence")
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
    func aFinishedChangeWhoseCommitIsKeptStartsTheShortSyncThatLandsIt() async throws {
        defer { keychain.delete() }
        let model = try await launched(waits: Self.shortWaits)
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        // The seal's own short sync would land the kept commit too: it runs first.
        try await Task.sleep(for: Self.shortWaits.syncDelay * 1.5)
        try refuseWrites()
        #expect(await change(model, current: "pw", new: "pw2"))
        try #require(model.hasPendingCommit)
        try allowWrites()

        try await waitUntil("the kept commit's landing") { !model.hasPendingCommit }
        let blob = try #require(try stored(id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw2").text == "secret")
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
        #expect(model.changeForm?.failure == Message.changeNotFinished, "the form did not say why the change did not run")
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
        let sealedElsewhere = try NotesCrypto.sealLockedNote(
            "arrives sealed", key: NotesCrypto.makeLockedNoteKey(id: arriving, password: "pw"))
        await line.beforeNextKeyringPut {
            _ = try otherConnection.sealPlainNote(id: arriving, now: 1) { _ in sealedElsewhere }
        }
        // The trigger waits for a locked row: the seal that brings it in writes a plain one, the settle a locked one.
        try exec(
            "CREATE TRIGGER refuse_settle BEFORE UPDATE ON notes WHEN OLD.id = '\(arriving)' AND OLD.text IS NULL "
                + "BEGIN SELECT RAISE(ABORT, 'refused'); END")
        defer { try? exec("DROP TRIGGER IF EXISTS refuse_settle") }

        #expect(await change(model, current: "pw", new: "pw2"))
        #expect(model.changeForm?.failure == nil, "a note the store kept failed the change")
        let left = try #require(try stored(arriving))
        #expect(model.attentionLine == .leftNotes(updatedAt: [left.updatedAt]), "the note the store kept is not named")
        #expect(try stored(arriving)?.blob == sealedElsewhere, "the refused write changed the row")
    }

    @Test
    func aChangeWhoseFormClosedWhileItWasBeingSentGoesOnAndEndsAsALeftNotesSentence() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let stubborn = try noted(model, "sealed elsewhere")
        let sealedElsewhere = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: stubborn, password: "another password 12"))
        try #require(try otherConnection.sealPlainNote(id: stubborn, now: 1) { _ in sealedElsewhere })
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let left = try #require(try stored(stubborn))
        await line.beforeNextKeyringPut { try await Task.sleep(for: .milliseconds(1_500)) }

        model.openChangeForm()
        let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
        try await Task.sleep(for: .milliseconds(600))
        #expect((model.changeForm?.isWorking == true), "the change ended before its PUT")
        model.closeChangeForm()
        #expect((model.changeForm?.isWorking == true), "the form's closing ended the change")

        await attempt.value
        #expect(model.changeForm?.failure == nil, "a finished change left a sentence for a form that is gone")
        #expect(model.attentionLine == .leftNotes(updatedAt: [left.updatedAt]))
        #expect(try await keyringVersion() == 2, "the form's closing kept the keyring from the server")
    }

    @Test
    func aWrongTypedCurrentPasswordKeepsTheSessionsVerifiedPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        try #require(model.hasVerifiedPassword)

        #expect(await change(model, current: "not it", new: "pw2") == false)
        #expect(model.changeForm?.failure == Message.wrongPassword)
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

        model.select(nil)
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

        model.select(nil)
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

        model.select(nil)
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
        guard screen(relaunched) == "ready" else { throw DidNot("the relaunch ended on \(screen(relaunched))") }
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
        let elsewhere = try NotesCrypto.sealLockedNote(
            "secret", key: NotesCrypto.makeLockedNoteKey(id: id, password: "another password 12"))
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        _ = try otherConnection.replaceLockedBlobs(
            [BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1)

        await model.syncNow()
        try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
        #expect(model.detail?.lockedLine?.failure == Message.lockedWithAnotherPassword)
        #expect(model.hasVerifiedPassword, "a keyring that still opens under the session's password lost it")
        #expect(!model.isOpen(id))

        model.select(nil)
        model.select(id)
        #expect(
            model.detail == .opening(LockedLine(isWorking: true)),
            "selecting it again opened nothing by itself")
    }

    @Test
    func aBlobAndTheKeyringRefusingTheSessionsPasswordSaysItChangedOnAnotherDevice() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealed = try #require(try stored(id)?.blob)
        let elsewhere = try NotesCrypto.sealLockedNote(
            "secret", key: NotesCrypto.makeLockedNoteKey(id: id, password: "another password 12"))
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        _ = try otherConnection.replaceLockedBlobs(
            [BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1)
        let masterKey = try #require(try keychain.masterKey())
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))

        model.saveEdit(id: id, to: "typed over the moved row")
        try await waitUntil("the keyring's refusal") { model.detail?.lockedLine?.failure == Message.changedElsewhere }
        #expect(model.detail?.isPrompt == true, "the detail offers no field for the password it asks for")
        #expect(!model.hasVerifiedPassword, "the password the keyring refused is still kept for the session")
        #expect(!model.isOpen(id))
    }

    @Test
    func aLeftNotesRefusalOfTheSessionPasswordAsksForThePasswordItWasLockedWithAndTheSessionKeepsItsOwn() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)

        model.select(left.id)
        try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
        #expect(model.detail?.lockedLine?.failure == Message.lockedWithAnotherPassword)
        #expect(model.detail?.isPrompt == true, "the detail offers no field for the password it asks for")
        #expect(model.hasVerifiedPassword, "the note's refusal dropped a password the keyring still opens under")
        #expect(!model.isOpen(left.id))
    }

    @Test
    func aTypoAtALeftNotesPromptIsSaidThereAndThePromptStaysAndTheSessionKeepsItsPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        model.select(left.id)
        try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }

        await model.openLockedNote(id: left.id, password: "typo")
        #expect(model.detail?.lockedLine?.failure == .wrongPassword)
        #expect(model.detail?.isPrompt == true, "a typo turned the detail back to the state with no field")
        #expect(model.hasVerifiedPassword, "a typo dropped the session's password")
    }

    @Test
    func aTypedPasswordThatOpensALeftNoteIsNotAdmittedWhileTheSessionHoldsItsOwn() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        model.select(left.id)
        try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }

        await model.openLockedNote(id: left.id, password: "another password 12")
        #expect(model.isOpen(left.id))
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
        model.select(left.id)
        try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }

        await model.openLockedNote(id: left.id, password: "another password 12")
        #expect(model.isOpen(left.id))
        let moved = try #require(try stored(left.id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(moved, id: left.id, password: "pw2").text == "sealed elsewhere")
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
    func anOpenStartedBeforeTheSessionEndedLandsNothingInTheNextOne() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "sealed elsewhere")
        let masterKey = try #require(try keychain.masterKey())
        let sealedElsewhere = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: id, password: "another password 12"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealedElsewhere })
        // Made before the open starts: each derivation here would hold the main actor past the open's.
        let stale = try NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: "pw")
        let restored = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "pw")
        model.select(nil)
        await model.syncNow()

        // The selection starts the session's own open; its derivation runs while the session ends and the next begins.
        model.select(id)
        try #require(model.detail?.lockedLine?.isWorking == true, "the selection started no open")
        try await api.replaceKeyring(with: stale)
        await model.syncNow()
        try #require(screen(model) == "unlock")
        try await api.replaceKeyring(with: restored)
        keychain.save(masterKey)
        model.appBecameActive()
        try #require(screen(model) == "ready")
        model.select(id)
        try #require(model.detail == .prompt(LockedLine()), "the next session's prompt did not stand before the open ended")

        // No reading shows the earlier open's end, so the detail is read once its derivation cannot be running.
        try await Task.sleep(for: .seconds(3))
        #expect(model.detail == .prompt(LockedLine()), "the earlier session's open landed in this one")
    }

    @Test
    func aNoteOpenedWithThePasswordAnotherDeviceChangedToIsNotMovedToTheSessionsStaleOne() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "sealed elsewhere")
        let masterKey = try #require(try keychain.masterKey())
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "pw2"))
        let sealedElsewhere = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw2"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealedElsewhere })
        model.select(nil)
        await model.syncNow()
        // The staleness read waits, so the session still holds the password the keyring no longer opens under.
        await line.holdNextKeyringRead()
        model.select(id)
        try await waitUntil("the staleness read") { await line.heldReadCount == 1 }
        try #require(model.hasVerifiedPassword)

        await model.openLockedNote(id: id, password: "pw2")
        #expect(model.isOpen(id))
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
        model.select(left.id)
        await line.set(.keyringReadsFail)

        await model.openLockedNote(id: left.id, password: "pw2")
        #expect(model.detail?.lockedLine?.failure == .noConnection)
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
        let sealedElsewhere = try NotesCrypto.sealLockedNote(
            "arrives sealed", key: NotesCrypto.makeLockedNoteKey(id: arriving, password: "pw"))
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
        model.select(left.id)
        try #require(model.detail?.lockedLine != nil)

        await model.openLockedNote(id: left.id, password: "another password 12")
        #expect(model.isOpen(left.id))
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
        model.select(id)
        await line.set(.keyringReadsFail)

        await model.openLockedNote(id: id, password: "pw")
        #expect(model.isOpen(id), "the open needed the server")
        #expect(!model.hasVerifiedPassword, "a password the keyring never checked was adopted")
    }

    @Test
    func theCurrentPasswordTypedAtALeftNoteSaysItWasLockedWithAnotherAndIsAdopted() async throws {
        defer { keychain.delete() }
        let left = try await leftByAChange(try await launched())
        let model = try await relaunched()
        model.select(left.id)
        try #require(model.detail?.lockedLine != nil)

        await model.openLockedNote(id: left.id, password: "pw2")
        #expect(model.detail?.lockedLine?.failure == .lockedWithAnotherPassword)
        #expect(model.detail?.isPrompt == true)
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

        model.select(left.id)
        try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
        #expect(model.detail?.lockedLine?.failure == Message.lockedWithAnotherPassword)
        #expect(model.detail?.isPrompt == true, "the detail offers no field for the password it asks for")
        #expect(model.hasVerifiedPassword, "a keyring read that refused nothing dropped the session's password")
        await model.openLockedNote(id: left.id, password: "another password 12")
        #expect(model.isOpen(left.id))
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

        await model.submitLockSheet(noteID: id, password: "pw")
        #expect(model.lockSheet?.failure == Message.wrongPassword)
    }

    @Test
    func aLockPressWithNoVerifiedPasswordOpensTheSheetAndItsSealAdmitsTheTypedPassword() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.select(id)
        try #require(!model.hasVerifiedPassword)

        model.pressLock()
        #expect(model.lockSheet == LockSheet(noteID: id))
        #expect(model.lockPress == nil, "a press with no password to seal with started a seal")

        await model.submitLockSheet(noteID: id, password: "pw")
        #expect(model.lockSheet == nil, "the sheet stayed up over the note it sealed")
        #expect(try stored(id)?.isLocked == true)
        #expect(model.detail == .lockedLook(LockedLine()))
        #expect(model.hasVerifiedPassword, "the password the keyring verified was not kept for the session")
    }

    @Test
    func theRowsAndTheLeftNotesSentenceDateANoteByTheModelsClockLocaleAndCalendar() async throws {
        defer { keychain.delete() }
        let edited = 1_700_000_000_000
        let clock = OSAllocatedUnfairLock(initialState: edited)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let model = AppModel(
            api: line, store: try LocalStore(path: storePath), keychain: keychain, idiom: .phone,
            now: { clock.withLock { $0 } }, locale: Locale(identifier: "de_DE"), calendar: utc)
        await model.start()
        await model.beginSetup(password: "pw")
        try #require(screen(model) == "ready")
        let id = try noted(model, "Plans")
        let note = try #require(model.notes.first { $0.id == id })
        // Edited 2023-11-14 22:13 UTC, read 26 hours later: two calendar days back in UTC, one east of it (the
        // simulator's Taipei among them), so the device's own calendar would say "gestern".
        clock.withLock { $0 = edited + 26 * 3_600_000 }

        #expect(model.rowLines(of: note).date == "vorgestern")
        #expect(
            model.leftNotesMessage(updatedAt: [note.updatedAt]).text
                == "Notes changed the password. One locked note still has the password it was locked with: the one "
                + "last edited vorgestern. To move it to the new password, open it with that password.")
    }

    @Test
    func aLockSheetSubmitNamingAnotherNoteSealsNothing() async throws {
        defer { keychain.delete() }
        let first = try await launched()
        let other = try noted(first, "other")
        let id = try noted(first, "secret")
        let model = try await relaunched()
        model.select(id)
        model.pressLock()
        try #require(model.lockSheet == LockSheet(noteID: id))

        await model.submitLockSheet(noteID: other, password: "pw")
        #expect(model.lockSheet == LockSheet(noteID: id), "a submit for another note took the sheet")
        #expect(try stored(other)?.isLocked == false, "a submit for another note sealed it")
    }

    @Test
    func aSheetThatRefusedATypoTakesTheNextSubmit() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.select(id)
        model.pressLock()

        await model.submitLockSheet(noteID: id, password: "typo")
        #expect(model.lockSheet == LockSheet(noteID: id, isWorking: false, failure: .wrongPassword))
        #expect(try stored(id)?.isLocked == false, "a typo sealed the note")

        await model.submitLockSheet(noteID: id, password: "pw")
        #expect(model.lockSheet == nil, "the sheet did not take the submit after a typo")
        #expect(try stored(id)?.isLocked == true)
    }

    @Test
    func aCancelledLockSheetClosesAndTheNextPressOpensItWithNoSentence() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.select(id)
        model.pressLock()
        await model.submitLockSheet(noteID: id, password: "typo")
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
        model.select(nil)
        try await waitUntil("the press's end") { model.lockPress == nil }
        #expect(try stored(id)?.isLocked == true)
        #expect(model.detail == nil, "a detail stands for a note that is not the selection")
    }

    @Test
    func aSessionPasswordRefusedAfterTheSelectionMovedIsSaidOnThePressAndOpensNoSheet() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let masterKey = try #require(try keychain.masterKey())
        try await api.replaceKeyring(with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))

        model.pressLock()
        model.select(nil)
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
        model.select(id)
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
        model.select(id)
        try await api.removeKeyring()
        model.pressLock()
        try #require(model.lockSheet != nil)

        await model.submitLockSheet(noteID: id, password: "pw")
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

        model.select(nil)
        #expect(model.lockPress == nil, "the refusal line stands on for a note that is not selected")
        model.select(id)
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
        model.select(one)
        #expect(
            model.attentionLine == .storeFailure(Message.couldNotCreate), "a selection change ended a refused create's sentence")

        model.delete(try #require(model.notes.first { $0.id == two }))
        #expect(model.storeFailure == .delete)
        model.select(two)
        #expect(
            model.attentionLine == .storeFailure(Message.couldNotDelete), "a selection change ended a refused delete's sentence")

        try allowWrites()
        model.select(one)
        model.delete(try #require(model.notes.first { $0.id == two }))
        try refuseWrites()
        model.undoDelete()
        #expect(model.storeFailure == .undo)
        model.select(nil)
        #expect(model.undoOffer != nil)
        #expect(model.attentionLine == .storeFailure(Message.couldNotUndo), "a selection change ended a refused undo's sentence")
    }

    @Test
    func aRefusedReadsSentenceStandsThroughASelectionChange() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "kept")
        model.select(nil)
        try exec("DROP TABLE notes")
        await line.set(.keyringReadsFail)
        await model.syncNow()
        #expect(model.attentionLine == .storeFailure(Message.couldNotRead))

        // Leaving a note asks the broken store to discard it, which has the delete's own sentence: only a selection that lands is tried.
        model.select(id)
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
        model.select(nil)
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
        model.openChangeForm()
        try refuseWrites()
        model.select(nil)
        model.openNewNote()
        #expect(model.attentionLine == .storeFailure(Message.couldNotCreate))
        #expect(await change(model, current: "typo", new: "pw2") == false)
        #expect(model.changeForm?.failure == Message.wrongPassword)
        model.select(id)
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
        #expect(model.changeForm?.failure == nil, "a refused change's sentence outlived its session")

        await model.unlock(with: "pw")
        #expect(screen(model) == "ready")
        #expect(model.attentionLine == nil)
        #expect(model.changeForm?.failure == nil)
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
        model.openChangeForm()
        #expect(await change(model, current: "typo", new: "pw2") == false)
        #expect(model.changeForm?.failure == Message.wrongPassword)

        model.closeChangeForm()
        model.openChangeForm()
        #expect(model.changeForm?.failure == nil, "the form opened on the last attempt's sentence")
    }

    @Test
    func aChangeFailingAfterItsFormClosedStandsNoSentenceAtTheFormsNextOpening() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        await line.set(.keyringPutNeverArrives)
        await line.beforeNextKeyringPut { try await Task.sleep(for: .seconds(1)) }
        model.openChangeForm()
        let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
        try await waitUntil("the change at its PUT") { (model.changeForm?.isWorking == true) }
        model.closeChangeForm()
        await attempt.value
        #expect(model.changeForm?.failure == nil, "a failure landed for a form that was gone")

        model.openChangeForm()
        #expect(model.changeForm?.failure == nil, "a failure stood at the form's next opening")
    }

    @Test
    func aRefusedWriteToAnOpenCopyKeepsTheTypingAndSaysSo() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        let sealed = try #require(try stored(id)?.blob)
        try refuseWrites()

        model.saveEdit(id: id, to: "typed more")
        #expect(model.isOpen(id), "a refused write closed the copy")
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "typed more", "a refused write dropped the typing")
        #expect(model.noteStoreFailure == Message.couldNotEdit, "a refused write said nothing")
        #expect(try stored(id)?.blob == sealed)

        try allowWrites()
        model.saveEdit(id: id, to: "typed more!")
        #expect(model.noteStoreFailure == nil)
        #expect(model.detail?.text == "typed more!")
        let written = try #require(try stored(id)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(written, id: id, password: "pw").text == "typed more!")
    }

    @Test
    func aKeystrokeOverACopyWhoseRowMovedShowsTheLockAndKeepsARefusedEditsSentence() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        let sealed = try #require(try stored(id)?.blob)
        try refuseWrites()
        model.saveEdit(id: id, to: "typed more")
        try allowWrites()
        let elsewhere = try NotesCrypto.sealLockedNote(
            "from elsewhere", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(
            try otherConnection.replaceLockedBlobs([BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1) == [id])

        model.saveEdit(id: id, to: "typed more!")
        #expect(
            model.noteStoreFailure == Message.couldNotEdit, "a keystroke over the moved row ended the refused edit's sentence")
        _ = try #require(model.selectedNote)
        #expect(model.detail?.lockedLine != nil, "the copy whose row moved is shown in an editor")
        #expect(try stored(id)?.blob == elsewhere, "the keystroke over the moved row wrote")
    }

    @Test
    func aCopyIsBornOnlyWithTheBlobTheStoreHoldsAfterItsDerivation() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        // Made without an edit, so no sync of its own follows to set the detail up again.
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "secret", now: 1)
        let before = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in before })
        await model.syncNow()
        try #require(model.notes.map(\.id) == [id])

        let moved = try NotesCrypto.sealLockedNote("moved meanwhile", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))

        // The selection reads the row in its own step; the derivation waits for the main actor, which this test holds
        // until the row has moved.
        model.select(id)
        try #require(try otherConnection.replaceLockedBlobs([BlobChange(id: id, expected: before, blob: moved)], now: 1) == [id])

        try await waitUntil("the open of the moved row") { model.isOpen(id) }
        #expect(model.detail?.lockedLine == nil)
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "moved meanwhile", "the copy was born with the blob read before the derivation")
    }

    @Test
    func aTypedUnlockOfARowThatMovedDuringItsDerivationOpensTheNewRow() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let before = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in before })
        let model = try await relaunched()
        model.select(id)
        try #require(model.detail?.lockedLine?.isWorking == false, "the detail is no prompt")

        let open = Task { await model.openLockedNote(id: id, password: "pw") }
        try await waitUntil("the open working") { model.detail?.lockedLine?.isWorking == true }
        let moved = try NotesCrypto.sealLockedNote("moved meanwhile", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(try otherConnection.replaceLockedBlobs([BlobChange(id: id, expected: before, blob: moved)], now: 1) == [id])

        await open.value
        #expect(model.isOpen(id))
        #expect(
            model.detail?.lockedLine == nil, "the detail stands with \(model.detail?.lockedLine?.failure?.text ?? "no sentence")")
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "moved meanwhile")
    }

    @Test
    func aRowThatCannotBeReadAgainAfterTheDerivationIsSaidNotUnlocked() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let sealed = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealed })
        model.select(nil)
        await model.syncNow()

        model.select(id)
        try exec("DROP TABLE notes")

        try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
        #expect(model.detail?.lockedLine?.failure == Message.couldNotUnlock, "the open ended as though the row were gone")
        #expect(!model.isOpen(id))
    }

    @Test
    func aRowThatCannotBeReadWhenTheOpenBeginsIsSaidAndTheUnlockTriesAgain() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let sealed = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealed })
        model.select(nil)
        await model.syncNow()
        try exec("ALTER TABLE notes RENAME TO aside")

        model.select(id)
        let said = Detail.opening(LockedLine(failure: .couldNotUnlock))
        #expect(model.detail == said, "a failed read of the row left the detail blank")
        #expect(!model.isOpen(id))
        #expect(model.hasVerifiedPassword, "a failed read of the row refused a password")

        try exec("ALTER TABLE aside RENAME TO notes")
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        #expect(model.detail?.lockedLine == nil)
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "sealed elsewhere")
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
        model.select(nil)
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
            model.detail == .lockedLook(LockedLine()), "the restored row's locked state does not stand")
    }

    @Test
    func aJustSealedNoteLeftAndSelectedAgainStaysOnTheJustSealedLook() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)

        model.select(nil)
        model.select(id)
        #expect(
            model.detail == .lockedLook(LockedLine()), "the note this session sealed opened by itself")
    }

    @Test
    func aNoteSealedHereThatTheSyncBringsBackLockedByAnotherDeviceOpensByItself() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        await model.syncNow()

        let masterKey = try #require(try keychain.masterKey())
        try await api.replaceRow(
            id, with: NotesCrypto.encryptNote("secret", id: id, key: masterKey), updatedAt: millisecondsSince1970() + 60_000)
        await model.syncNow()
        try #require(try stored(id)?.isLocked == false, "the pull did not unlock the row")
        try await api.replaceRow(
            id, with: NotesCrypto.sealLockedNote("secret", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw")),
            updatedAt: millisecondsSince1970() + 120_000)
        await model.syncNow()

        #expect(
            model.detail == .opening(LockedLine(isWorking: true)),
            "a note another device locked again still shows the look of this session's seal")
        try await waitUntil("the open") { model.isOpen(id) }
        #expect(model.detail?.lockedLine == nil)
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "secret")
    }

    @Test
    func aNoteSealedHereOpenedEditedAndLockedAgainStaysOnTheJustSealedLookOnceLeft() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        model.saveEdit(id: id, to: "edited")
        model.pressLock()
        #expect(model.detail == .lockedLook(LockedLine()))

        model.select(nil)
        model.select(id)
        #expect(model.detail == .lockedLook(LockedLine()), "the edit ended the seal here")
    }

    @Test
    func aRelockedNoteTheSessionDidNotSealStaysLockedUntilAnUnlockPressAndOpensByItselfOnceLeft() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        let sealed = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealed })
        model.select(nil)
        await model.syncNow()
        model.select(id)
        try await waitUntil("the open") { model.isOpen(id) }

        model.pressLock()
        #expect(!model.isOpen(id))
        #expect(model.detail == .lockedLook(LockedLine()), "the relock left the note on another look")
        await model.syncNow()
        #expect(!model.isOpen(id), "a sync opened a note the user locked again")
        #expect(model.detail == .lockedLook(LockedLine()))

        await model.openLockedNote(id: id)
        #expect(model.isOpen(id), "the Unlock press did not open the note locked again")
        #expect(model.detail?.lockedLine == nil)
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "sealed elsewhere")

        model.pressLock()
        #expect(
            model.detail == .lockedLook(LockedLine()), "the second relock left the note on another look")
        model.select(nil)
        model.select(id)
        #expect(
            model.detail == .opening(LockedLine(isWorking: true)), "a relock sealed the note here")
    }

    @Test
    func aWrongPasswordTypedInTheLockSheetKeepsTheSessionsPassword() async throws {
        defer { keychain.delete() }
        let first = try await launched()
        let opened = try noted(first, "sealed in the first session")
        let plain = try noted(first, "locked through the sheet")
        first.select(opened)
        try await locked(first, id: opened)
        let model = try await relaunched()
        model.select(plain)
        model.pressLock()
        #expect(model.lockSheet == LockSheet(noteID: plain))

        // Through the screens a password reaches the session under a standing sheet.
        model.select(opened)
        await model.openLockedNote(id: opened, password: "pw")
        #expect(model.isOpen(opened))
        model.select(plain)
        #expect(model.lockSheet == LockSheet(noteID: plain))

        await model.submitLockSheet(noteID: plain, password: "typo")
        #expect(model.lockSheet == LockSheet(noteID: plain, isWorking: false, failure: .wrongPassword))
        #expect(model.hasVerifiedPassword, "a typo in the lock sheet dropped the session's password")
        #expect(try stored(plain)?.isLocked == false)
    }

    @Test
    func anEarlierSpellsSentenceDoesNotStandAgainWhenTheNoteBecomesLockedWhileSelected() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        model.select(left.id)
        try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
        await model.openLockedNote(id: left.id, password: "another password 12")
        #expect(model.isOpen(left.id))
        let sealedBefore = try #require(try stored(left.id)?.blob)
        let moved = try NotesCrypto.sealLockedNote(
            "moved elsewhere", key: NotesCrypto.makeLockedNoteKey(id: left.id, password: "pw2"))
        _ = try otherConnection.replaceLockedBlobs(
            [BlobChange(id: left.id, expected: sealedBefore, blob: moved)], now: 1)

        await model.syncNow()
        #expect(
            model.detail == .opening(LockedLine(isWorking: true)),
            "the earlier spell's sentence stands over the locked state")
        try await waitUntil("the open") { model.isOpen(left.id) }
        #expect(model.detail?.lockedLine == nil, "the locked state stands over the note it opened")
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "moved elsewhere")
    }

    @Test
    func aSheetWhoseSealRunsIgnoresADismissal() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.select(id)
        await line.holdNextKeyringRead()
        model.pressLock()

        let submit = Task { await model.submitLockSheet(noteID: id, password: "pw") }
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
        model.select(id)

        func endSession(to password: String) async throws {
            try await api.replaceKeyring(
                with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: password))
            await model.syncNow()
            try await waitUntil("the unlock screen") { screen(model) == "unlock" }
            await model.unlock(with: password)
            try #require(screen(model) == "ready")
            model.select(id)
        }
        // A press's task ends in its derivation's time, and nothing of it is left to read: the test waits it out.
        func releaseTheHeldRead() async throws {
            await line.releaseHeldRead()
            try await Task.sleep(for: .seconds(1))
        }

        await line.holdNextKeyringRead()
        model.pressLock()
        let submit = Task { await model.submitLockSheet(noteID: id, password: "pw") }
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
        model.openChangeForm()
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
        await attempt.value
        #expect(model.changeForm?.failure == nil, "a change of the ended session left its sentence in the new one")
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

        model.select(second)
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

        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        #expect(model.isLockNoteEnabled, "Lock is not offered for an open copy")
    }

    @Test
    func anOpenCopysEditsAreSealedIntoItsBlobOneAfterAnother() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        #expect(model.detail?.lockedLine == nil, "the locked detail stands over the note it opened")

        model.saveEdit(id: id, to: "one")
        model.saveEdit(id: id, to: "two")
        #expect(model.isOpen(id), "an edit of the open copy closed it")
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "two")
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
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        let sealed = try #require(try stored(id)?.blob)
        let elsewhere = try NotesCrypto.sealLockedNote(
            "from elsewhere", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        #expect(
            try otherConnection.replaceLockedBlobs([BlobChange(id: id, expected: sealed, blob: elsewhere)], now: 1) == [id])

        model.saveEdit(id: id, to: "typed over it")
        #expect(!model.isOpen(id), "the copy stayed open over a blob it was not opened from")
        #expect(try stored(id)?.blob == elsewhere, "the edit was written over the other device's blob")
        #expect(model.detail == .opening(LockedLine(isWorking: true)))
        try await waitUntil("the open of the moved row") { model.isOpen(id) }
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "from elsewhere")
    }

    @Test
    func aSyncClosesACopyWhoseBlobWasReplacedAndKeepsOneTheStoreStillBacks() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let replaced = try noted(model, "replaced")
        try await locked(model, id: replaced)
        await model.openLockedNote(id: replaced)
        #expect(model.isOpen(replaced))
        let kept = try noted(model, "kept")
        try await locked(model, id: kept)
        await model.openLockedNote(id: kept)
        #expect(model.isOpen(kept))
        let sealed = try #require(try stored(replaced)?.blob)
        let elsewhere = try NotesCrypto.sealLockedNote(
            "from elsewhere", key: NotesCrypto.makeLockedNoteKey(id: replaced, password: "pw"))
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
        let blob = try NotesCrypto.sealLockedNote("sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in blob })

        await model.syncNow()
        try await waitUntil("the sealed note's open") { model.isOpen(id) }
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "sealed elsewhere")
    }

    @Test
    func aSyncLeavesTheJustSealedDetailAsItStands() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        try #require(model.detail == .lockedLook(LockedLine()))

        await model.syncNow()
        #expect(model.detail == .lockedLook(LockedLine()))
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
            model.detail == .lockedLook(LockedLine()), "the change opened the note this session sealed")
        #expect(!model.isOpen(id))
    }

    @Test
    func aTypoAtTheUnlockPromptIsSaidThereAndTheRightPasswordOpensTheNoteAndIsKept() async throws {
        defer { keychain.delete() }
        let first = try await launched()
        let id = try noted(first, "secret")
        try await locked(first, id: id)
        let model = try await relaunched()
        model.select(id)
        try #require(model.detail == .prompt(LockedLine()))

        await model.openLockedNote(id: id, password: "typo")
        #expect(model.detail?.lockedLine?.failure == .wrongPassword)
        #expect(model.detail == .prompt(LockedLine(failure: .wrongPassword)))
        #expect(!model.isOpen(id))
        #expect(!model.hasVerifiedPassword, "a refused password was kept for the session")

        await model.openLockedNote(id: id, password: "pw")
        #expect(model.isOpen(id))
        #expect(model.detail?.lockedLine == nil, "the prompt stands over the note it opened")
        _ = try #require(model.selectedNote)
        #expect(model.detail?.text == "secret")
        #expect(model.hasVerifiedPassword, "the password that opened the note was not kept for the session")
    }

    @Test
    func aStaleKeyTakesTheSessionDownToTheUnlockScreen() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let opened = try noted(model, "secret")
        try await locked(model, id: opened)
        await model.openLockedNote(id: opened)
        #expect(model.isOpen(opened))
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
        #expect(unlockPrompt(model) == .changedElsewhere)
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
        #expect(model.changeForm?.failure == nil, "a form that is closing was given a sentence")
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
        #expect(model.changeForm?.failure == .changedElsewhere)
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
        #expect(model.changeForm?.failure == nil)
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
        #expect(model.changeForm?.failure == .noConnection)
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
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))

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
        let sealedElsewhere = try NotesCrypto.sealLockedNote(
            "arrives sealed", key: NotesCrypto.makeLockedNoteKey(id: arriving, password: "pw"))
        await line.beforeNextKeyringPut {
            _ = try otherConnection.sealPlainNote(id: arriving, now: 1) { _ in sealedElsewhere }
        }

        #expect(await change(model, current: "pw", new: "pw2"))
        #expect(model.changeForm?.failure == nil)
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

        model.select(nil)
        model.undoDelete()
        #expect(model.selectedNoteID == nil, "the undo selected a note whose delete had cleared no selection")
        #expect(Set(model.notes.map(\.id)) == [other, open])
    }

    @Test
    func theStandardWaitsAreTheOnesTheSpecNames() {
        #expect(Waits.standard.launchFloor == .seconds(1))
        #expect(Waits.standard.syncDelay == .seconds(2))
        #expect(Waits.standard.undoOffer == .seconds(5))
        #expect(Waits.standard.recheck == .seconds(5))
        // An Undo can follow the delete's upload, so the restore over a delete the server holds is a path users meet.
        #expect(Waits.standard.undoOffer > Waits.standard.syncDelay)
    }

    @Test
    func theUndoOfferEndsItsWaitAfterItsDelete() async throws {
        defer { keychain.delete() }
        let model = try await launched(waits: Self.shortWaits)
        _ = try noted(model, "one")
        model.delete(try #require(model.selectedNote))
        let offered = ContinuousClock.now
        try #require(model.undoOffer != nil)

        try await waitUntil("the offer's end") { model.undoOffer == nil }
        let stood = ContinuousClock.now - offered
        #expect(stood >= Self.shortWaits.undoOffer * 0.9, "the offer stood \(stood)")
    }

    @Test
    func aNewNoteAsksForTheFocusUntilItIsLeft() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "one")
        #expect(model.selectedNoteID == id)
        #expect(model.focusRequest != nil, "New Note asked for no focus on the note it created")

        model.select(nil)
        #expect(model.focusRequest == nil, "the focus request outlived its note's selection")
    }

    @Test
    func newNoteClearsTheSearchAndReturnsFromThePreviewToTheEditor() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        _ = try noted(model, "one")
        model.searchQuery = "one"
        model.showsPreview = true
        try #require(model.showsPreview)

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

        model.select(one)
        #expect(!model.showsPreview, "the next note opened in the preview")
        model.showsPreview = true
        model.select(nil)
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
        await model.openLockedNote(id: sealed)
        #expect(model.isOpen(sealed))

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
        #expect(unlockPrompt(second.model) == .unlockFirstDevicePrompt)

        await second.model.syncNow()
        #expect(screen(second.model) == "unlock")
        #expect(unlockPrompt(second.model) == .unlockFirstDevicePrompt, "a sync on the unlock screen changed its prompt")
        #expect(
            await line.changesReads == changesRead, "a sync on the unlock screen asked the server for changes")

        await second.model.unlock(with: "typo")
        #expect(formFailure(second.model) == .wrongPassword)
        #expect(screen(second.model) == "unlock")
        #expect(!second.model.hasVerifiedPassword, "a refused password was kept for the session")

        await second.model.unlock(with: "pw")
        #expect(screen(second.model) == "ready")
        #expect(formFailure(second.model) == nil)
        #expect(second.model.hasVerifiedPassword, "the password the keyring verified was not kept for the session")
        #expect(second.keychain.read() == keychain.read(), "the second device does not hold the first one's key")
    }

    @Test
    func aKeychainReadThatFailsAtLaunchAsksForThePasswordUnderTheKeychainSentenceAndKeepsTheItem() async throws {
        defer { keychain.delete() }
        _ = try await launched()
        let saved = keychain.read()
        guard case .key = saved else { throw DidNot("setup kept no key in the Keychain: \(saved)") }
        var refusingCopy = SecItemCalls.system
        refusingCopy.copy = { _, _ in errSecInteractionNotAllowed }
        let failing = MasterKeychain(service: keychain.service, calls: refusingCopy)
        let model = try openModel(keychain: failing)

        await model.start()
        #expect(screen(model) == "unlock")
        #expect(unlockPrompt(model) == .unlockPasswordPrompt)
        #expect(formFailure(model) == .unlockKeychainUnreadable)
        #expect(keychain.read() == saved, "the launch's failed read touched the Keychain item")
    }

    @Test
    func theUnlockScreenOfAnUnreadableKeychainReadsItAgainWhenTheAppBecomesActive() async throws {
        defer { keychain.delete() }
        _ = try await launched()
        let readable = OSAllocatedUnfairLock(initialState: false)
        var flakyCopy = SecItemCalls.system
        flakyCopy.copy = { query, result in
            readable.withLock { $0 } ? SecItemCalls.system.copy(query, &result) : errSecInteractionNotAllowed
        }
        let flaky = MasterKeychain(service: keychain.service, calls: flakyCopy)
        let model = try openModel(keychain: flaky)
        await model.start()
        #expect(screen(model) == "unlock")

        model.appBecameActive()
        try await Task.sleep(for: .milliseconds(100))
        #expect(screen(model) == "unlock", "a Keychain still locked left the unlock screen")
        #expect(formFailure(model) == .unlockKeychainUnreadable)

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
        let model = try openModel(keychain: keychain, waits: Self.shortWaits)
        await model.start()
        #expect(screen(model) == "noConnection")
        let launchReads = await line.keyringReads

        try await waitUntil("two rechecks") { await line.keyringReads >= launchReads + 2 }
        #expect(screen(model) == "noConnection")

        await line.set(.none)
        try await waitUntil("the recheck that reaches the server") { screen(model) == "setup" }
    }

    @Test
    func setupThatLostTheRaceUnlocksWithTheTypedPasswordOrShowsItsRefusalOnTheUnlockScreen() async throws {
        defer { keychain.delete() }
        let typo = try device("second")
        defer { typo.keychain.delete() }
        let right = try device("third")
        defer { right.keychain.delete() }
        await typo.model.start()
        await right.model.start()
        try #require(screen(typo.model) == "setup" && screen(right.model) == "setup")
        _ = try await launched()

        await typo.model.beginSetup(password: "typo")
        #expect(screen(typo.model) == "unlock")
        #expect(formFailure(typo.model) == .wrongPassword)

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
        await model.start()

        await model.beginSetup(password: "pw")
        #expect(formFailure(model) == .noConnection)
        #expect(screen(model) == "setup")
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
        let asked = try #require(model.focusRequest, "New Note asked for no focus")

        model.select(id)
        #expect(model.focusRequest == asked, "assigning the selection again took the focus request")
    }

    @Test
    func aRefusedEditsSentenceStandsUnderTheNoteAndLeavesTheAttentionLineToTheOffer() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let open = try noted(model, "open")
        let gone = try noted(model, "gone")
        model.select(open)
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
        let second = try device("second")
        defer { second.keychain.delete() }
        await second.model.start()
        try #require(screen(second.model) == "setup")
        _ = try await launched()
        await line.set(.keyringReadsFail)

        await second.model.beginSetup(password: "pw")
        #expect(screen(second.model) == "noConnection", "the setup ended on \(screen(second.model))")
    }

    @Test
    func aSetupThatLandsSaysNothingOfTheAttemptThatFailed() async throws {
        defer { keychain.delete() }
        await line.set(.keyringPutNeverArrives)
        let model = try openModel(keychain: keychain)
        await model.start()
        await model.beginSetup(password: "pw")
        try #require(formFailure(model) == .noConnection, "the failed setup said something else")

        await line.set(.none)
        await model.beginSetup(password: "pw")
        #expect(screen(model) == "ready")
        #expect(formFailure(model) == nil, "a setup that landed kept the last attempt's sentence")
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
        second.model.select(id)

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
        model.openChangeForm()
        let first = Task { await model.changePassword(current: "pw", new: "pw2") }
        try await waitUntil("the change at its read") { await line.heldReadCount > 0 }

        await model.changePassword(current: "pw", new: "pw3")
        #expect(model.changeForm?.isWorking == true, "the second press ended the first change")
        await line.releaseHeldRead()
        await first.value
        #expect(model.changeForm?.isShown == false, "the first change did not finish")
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
        await attempt.value
        #expect(model.attentionLine == nil, "a change of the ended session named a note in the new one")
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
        let left = try #require(try stored(future))
        #expect(model.attentionLine == .leftNotes(updatedAt: [left.updatedAt]), "the row this build cannot read is not named")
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
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        let sealed = try #require(try stored(id)?.blob)
        let elsewhere = try NotesCrypto.sealLockedNote(
            "edited elsewhere", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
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
        await model.openLockedNote(id: id, password: "typo")
        #expect(model.detail?.lockedLine?.failure == .wrongPassword)
        try #require(model.detail?.lockedLine?.failure == .wrongPassword, "the typo left no sentence")

        #expect(await change(model, current: "pw", new: "pw2"))
        #expect(
            model.detail == .lockedLook(LockedLine()),
            "a change that moved the note kept the earlier attempt's sentence")
    }

    @Test
    func aFinishedChangeLeavesANoteSealedMeanwhileOnTheJustSealedLook() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")

        #expect(try await changeSealingMeanwhile(model))
        model.select(nil)
        model.select(id)
        #expect(
            model.detail == .lockedLook(LockedLine()),
            "the change left the note this session sealed meanwhile to open by itself")
    }

    @Test
    func aSettleWriteThatLandsNamesNoNote() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        _ = try noted(model, "secret")

        #expect(try await changeSealingMeanwhile(model))
        #expect(model.attentionLine == nil, "the settle's write that landed named the note as left")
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
            let sealed = try NotesCrypto.sealLockedNote("arrives", key: NotesCrypto.makeLockedNoteKey(id: row, password: "pw"))
            try #require(try otherConnection.sealPlainNote(id: row, now: 1) { _ in sealed })
        }
        try await api.replaceKeyring(
            with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: "another password 12"))

        await line.releaseHeldPut()
        await model.syncNow()
        await attempt.value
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
        let model = try await launched(waits: Self.shortWaits)
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "typed", now: 1)
        await model.syncNow()
        try #require(try otherConnection.setText(id: id, text: "", now: millisecondsSince1970()))
        await model.syncNow()
        model.select(id)

        model.select(nil)
        try await waitUntil("the tombstone's push") { await api.row(id)?.isDeleted == true }
    }

    @Test
    func aDiscardTheStoreRefusedSaysCouldNotDelete() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        model.openNewNote()
        try refuseWrites()

        model.select(nil)
        #expect(model.storeFailure == .delete, "a discard the store refused said nothing")
        #expect(model.attentionLine == .storeFailure(Message.couldNotDelete))
    }

    @Test
    func aSecondLockPressDuringASheetsSealLeavesTheSheetWorking() async throws {
        defer { keychain.delete() }
        let id = try noted(try await launched(), "secret")
        let model = try await relaunched()
        model.select(id)
        await line.holdNextKeyringRead()
        model.pressLock()
        let submit = Task { await model.submitLockSheet(noteID: id, password: "pw") }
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
        let model = try await launched(waits: Self.shortWaits)
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "secret", now: 1)
        await model.syncNow()
        let plain = try #require(await api.row(id)?.blob, "the note never reached the server")
        model.select(id)
        try await locked(model, id: id)

        try await waitUntil("the seal's push") { await api.row(id)?.blob != plain }
    }

    @Test
    func anEditIsPushedWithNoFurtherKeystroke() async throws {
        defer { keychain.delete() }
        let model = try await launched(waits: Self.shortWaits)
        let id = try noted(model, "typed")
        #expect(await api.row(id) == nil, "the keystroke was pushed at once")

        try await waitUntil("the edit's push") { await api.row(id) != nil }
    }

    @Test
    func anEditsSyncRestartsWithEachKeystroke() async throws {
        defer { keychain.delete() }
        let model = try await launched(waits: Self.shortWaits)
        let id = try noted(model, "typed")
        try await Task.sleep(for: Self.shortWaits.syncDelay * 0.6)
        model.saveEdit(id: id, to: "typed more")
        try await Task.sleep(for: Self.shortWaits.syncDelay * 0.7)

        #expect(await api.row(id) == nil, "the first keystroke's sync ran though a later keystroke came")
        try await waitUntil("the last keystroke's push") { await api.row(id) != nil }
    }

    @Test
    func aKeystrokeOnARowDeletedMeanwhileIsNoRefusedEdit() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "typed")
        _ = try otherConnection.deleteNote(id: id, now: millisecondsSince1970())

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
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))

        model.select(nil)
        model.select(id)
        #expect(model.isOpen(id), "leaving the note and selecting it again closed its copy")
        #expect(model.detail?.lockedLine == nil, "a note with an open copy got the locked detail")
    }

    @Test
    func anUnlockPressWithNoPasswordForTheSessionSaysNothing() async throws {
        defer { keychain.delete() }
        let first = try await launched()
        let id = try noted(first, "secret")
        try await locked(first, id: id)
        let model = try await relaunched()
        model.select(id)
        try #require(model.detail == .prompt(LockedLine()), "the new session kept the last one's seal")

        await model.openLockedNote(id: id)
        #expect(model.detail == .prompt(LockedLine()), "an Unlock press with no password ended as a failure")
    }

    @Test
    func anUnlockPressForANoteThatIsNotSelectedOpensNothing() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)

        await model.openLockedNote(id: left.id, password: "another password 12")
        #expect(!model.isOpen(left.id), "an Unlock press opened a note that is not selected")
    }

    @Test
    func anOpenThatBeginsTakesTheLastAttemptsSentenceAway() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        await model.openLockedNote(id: id, password: "typo")
        #expect(model.detail?.lockedLine?.failure == .wrongPassword)
        try #require(model.detail?.lockedLine?.failure == .wrongPassword, "the typo left no sentence")

        let open = Task { await model.openLockedNote(id: id, password: "pw") }
        try await waitUntil("the open working") { model.detail?.lockedLine?.isWorking == true }
        #expect(model.detail?.lockedLine?.failure == nil, "the last attempt's sentence stands while the open works")
        await open.value
        #expect(model.isOpen(id))
    }

    @Test
    func anUnlockPressOnANoteWhoseRowIsGoneSaysNothing() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        _ = try otherConnection.deleteNote(id: id, now: millisecondsSince1970())

        await model.openLockedNote(id: id)
        #expect(model.detail == .lockedLook(LockedLine()), "a note whose row is gone was said not unlocked")
        #expect(!model.isOpen(id))
    }

    @Test
    func aBlobThisBuildCannotReadIsSaidUnreadableUnderTheSessionsPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "from a newer build")
        _ = try rowLockedByALaterBuild(id, text: "from a newer build")
        model.select(nil)
        model.select(id)

        try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
        #expect(
            model.detail?.lockedLine?.failure == Message.unlockNoteUnreadable,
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
        let model = try await launched(waits: Self.shortWaits)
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
        // The undo comes after the delete's push, so the offer outlasts the sync wait and the push it starts.
        let model = try await launched(
            waits: Waits(launchFloor: .zero, syncDelay: .milliseconds(200), undoOffer: .seconds(2), recheck: .seconds(5)))
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "secret", now: 1)
        await model.syncNow()
        model.delete(try #require(model.notes.first))
        try await waitUntil("the delete's push") { await api.row(id)?.isDeleted == true }

        model.undoDelete()
        try await waitUntil("the undo's push") { await api.row(id)?.isDeleted == false }
    }

    @Test
    func aNewOffersWaitStartsAtItsOwnDeleteAndTheFirstsTimerLeavesIt() async throws {
        defer { keychain.delete() }
        let model = try await launched(waits: Self.shortWaits)
        _ = try noted(model, "one")
        model.delete(try #require(model.selectedNote))
        let first = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(500))
        let two = try noted(model, "two")
        model.delete(try #require(model.selectedNote))
        try #require(model.undoOffer?.note.id == two, "the second delete offered no undo")
        try await Task.sleep(until: first + Self.shortWaits.undoOffer * 1.25, clock: .continuous)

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
        var waits = Waits.standard
        waits.recheck = .seconds(60)
        let model = try openModel(keychain: keychain, waits: waits)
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
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))
        try exec("DROP TABLE notes")

        await model.syncNow()
        #expect(!model.isOpen(id), "a copy whose row cannot be read stayed open")
    }

    @Test
    func aLeftNoteTheSelectionOpensSaysItWasLockedWithAnotherPassword() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        model.select(nil)
        model.select(left.id)

        try await waitUntil("the open's refusal") { model.detail?.lockedLine?.failure != nil }
        #expect(
            model.detail?.lockedLine?.failure == Message.lockedWithAnotherPassword,
            "the open with the session's password ended on \(model.detail?.lockedLine?.failure?.text ?? "no sentence")")
        #expect(model.detail?.isPrompt == true, "the detail did not ask for the password it was locked with")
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

    @Test
    func aChangePressedWhileAKeptCommitLandsWaitsForTheLandingAndMovesEveryNote() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "secret", now: 1)
        let sealedUnderOld = try NotesCrypto.sealLockedNote("secret", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealedUnderOld })
        var arriving: [String] = []
        for _ in 1...5 {
            let row = UUID().uuidString.lowercased()
            try otherConnection.createNote(id: row, text: "arrives", now: 1)
            arriving.append(row)
        }
        await model.syncNow()
        let arrivals = arriving
        let otherConnection = otherConnection
        await line.beforeNextKeyringPut {
            for row in arrivals {
                let sealed = try NotesCrypto.sealLockedNote(
                    "arrives", key: NotesCrypto.makeLockedNoteKey(id: row, password: "pw"))
                _ = try otherConnection.sealPlainNote(id: row, now: 1) { _ in sealed }
            }
        }
        try exec(
            "CREATE TRIGGER refuse_commit BEFORE UPDATE ON notes WHEN OLD.id = '\(id)' "
                + "BEGIN SELECT RAISE(ABORT, 'refused'); END")
        await change(model, current: "pw", new: "pw2")
        try #require(model.hasPendingCommit)
        try exec("DROP TRIGGER refuse_commit")

        let landing = Task { await model.syncNow() }
        try await waitUntil("the kept commit's write") { (try? stored(id)?.blob) != sealedUnderOld }
        #expect(await change(model, current: "pw2", new: "pw3"))
        await landing.value
        for row in [id] + arriving {
            let blob = try #require(try stored(row)?.blob)
            #expect(
                (try? NotesCrypto.unlockLockedNote(blob, id: row, password: "pw3")) != nil,
                "a note the landing moved was left behind by the change pressed meanwhile")
        }
        #expect(model.attentionLine == nil)
    }

    @Test
    func aFinishedChangeUploadsTheNotesItMovedWithNoFurtherTrigger() async throws {
        defer { keychain.delete() }
        let model = try await launched(waits: Self.shortWaits)
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "secret", now: 1)
        let sealed = try NotesCrypto.sealLockedNote("secret", key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        try #require(try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealed })
        let arriving = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: arriving, text: "arrives sealed", now: 1)
        await model.syncNow()
        try #require(await api.row(id)?.blob == sealed, "the locked note never reached the server")
        let arrivingSealed = try NotesCrypto.sealLockedNote(
            "arrives sealed", key: NotesCrypto.makeLockedNoteKey(id: arriving, password: "pw"))
        let otherConnection = otherConnection
        await line.beforeNextKeyringPut {
            _ = try otherConnection.sealPlainNote(id: arriving, now: 1) { _ in arrivingSealed }
        }

        #expect(await change(model, current: "pw", new: "pw2"))
        let moved = try #require(try stored(id)?.blob)
        let settled = try #require(try stored(arriving)?.blob)
        #expect(try NotesCrypto.unlockLockedNote(settled, id: arriving, password: "pw2").text == "arrives sealed")
        try await waitUntil("the moved notes' push") {
            let pushed = await api.row(id)?.blob
            let pushedArrival = await api.row(arriving)?.blob
            return pushed == moved && pushedArrival == settled
        }
    }

    @Test
    func anUndoneDeleteOfANoteOpenInTheSessionShowsItLocked() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        await model.openLockedNote(id: id)
        #expect(model.isOpen(id))

        model.delete(try #require(model.selectedNote))
        model.undoDelete()
        #expect(model.selectedNoteID == id)
        #expect(!model.isOpen(id), "the delete left the note's copy open")
        #expect(model.detail == .lockedLook(LockedLine()))
    }

    @Test
    func aLaunchWhoseKeychainAndRecordReadsFailKeepsItsPromptAndSentenceWhenARecheckReachesTheServer() async throws {
        defer { keychain.delete() }
        _ = try await launched()
        var refusingCopy = SecItemCalls.system
        refusingCopy.copy = { _, _ in errSecInteractionNotAllowed }
        let failing = MasterKeychain(service: keychain.service, calls: refusingCopy)
        await line.set(.keyringReadsFail)
        let model = try openModel(keychain: failing, waits: Self.shortWaits)
        await model.start()
        try #require(screen(model) == "noConnection")

        await line.set(.none)
        try await waitUntil("the recheck that reaches the server") { screen(model) == "unlock" }
        #expect(unlockPrompt(model) == .unlockPasswordPrompt)
        #expect(formFailure(model) == .unlockKeychainUnreadable)
    }

    @Test
    func aDeleteOfARowAlreadyDeletedHereSaysNothingAndOffersNoUndo() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = UUID().uuidString.lowercased()
        try otherConnection.createNote(id: id, text: "uploaded", now: 1)
        await model.syncNow()
        try #require(await api.row(id) != nil, "the note never reached the server")
        let listed = try #require(model.notes.first { $0.id == id })
        _ = try #require(try otherConnection.deleteNote(id: id, now: 2))
        try #require(try tombstoneCount(id) == 1)

        model.delete(listed)
        #expect(model.undoOffer == nil, "a delete of a row already deleted offered an undo")
        #expect(model.storeFailure == nil)
        #expect(model.notes.isEmpty)
    }

    @Test
    func aLeftNoteThatAPullRewrapsWithItsDateKeptIsNoLongerNamed() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let left = try await leftByAChange(model)
        await model.syncNow()
        let rewrapped = try NotesCrypto.sealLockedNote(
            "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(id: left.id, password: "pw2"))
        try await api.replaceRow(left.id, with: rewrapped, updatedAt: left.updatedAt)

        await model.syncNow()
        #expect(try stored(left.id)?.blob == rewrapped, "the pull did not take the rewrap")
        #expect(try stored(left.id)?.updatedAt == left.updatedAt)
        #expect(model.attentionLine == nil, "the sentence names a note another device moved to the new password")
    }

    enum LockedNoteKeyring {
        case unreachable
        case sayingNothing
        case damaged
    }

    private func rowLockedByALaterBuild(_ id: String, text: String) throws -> Data {
        let sealed = try NotesCrypto.sealLockedNote(text, key: NotesCrypto.makeLockedNoteKey(id: id, password: "pw"))
        let sealedByStore = try otherConnection.sealPlainNote(id: id, now: 1) { _ in sealed }
        guard sealedByStore else { throw DidNot("the store did not seal the row") }
        let unreadable = sealed.prefix(60)
        try exec("UPDATE notes SET blob = X'\(unreadable.map { String(format: "%02x", $0) }.joined())' WHERE id = '\(id)'")
        return unreadable
    }

    private func changeSealingMeanwhile(_ model: AppModel) async throws -> Bool {
        await line.holdNextKeyringPut()
        model.openChangeForm()
        let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
        try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
        model.pressLock()
        try await waitUntil("the seal meanwhile") { model.selectedNote?.isLocked == true && model.lockPress == nil }
        await line.releaseHeldPut()
        await attempt.value
        return model.changeForm?.isShown == false
    }

    private func endSession(of model: AppModel, unlockedBy password: String) async throws {
        try await api.replaceKeyring(
            with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: password))
        await model.syncNow()
        try await waitUntil("the unlock screen") { screen(model) == "unlock" }
        await model.unlock(with: password)
        guard screen(model) == "ready" else { throw DidNot("the unlock with the new password ended on \(screen(model))") }
    }
}

extension Detail {
    fileprivate var isPrompt: Bool {
        guard case .prompt = self else { return false }
        return true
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
    private var keyringsAsked = 0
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

    var keyringReads: Int {
        keyringsAsked
    }

    func changes(since: Int) async throws -> ChangesResponse {
        changesAsked += 1
        return try await server.changes(since: since)
    }

    func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome {
        try await server.putNote(id: id, baseVersion: baseVersion, content: content)
    }

    func keyring() async throws -> KeyringState {
        keyringsAsked += 1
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
