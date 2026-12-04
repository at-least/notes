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

    /// A note with `text`, its id.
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
        try LocalStore(path: directory.appendingPathComponent("notes.sqlite")).notes()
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
    private func exec(_ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(directory.appendingPathComponent("notes.sqlite").path, &db) == SQLITE_OK else {
            sqlite3_close(db)
            throw StoreRefused("the store's file did not open")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw StoreRefused(String(cString: sqlite3_errmsg(db)))
        }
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
        #expect(model.storeFailure == .underNote(Message.couldNotSave))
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
        #expect(model.storeFailure == .inList(Message.couldNotSave))
        #expect(model.noteStoreFailure == nil)
        #expect(try storedRows().count == 1)

        model.delete(try #require(model.notes.first))
        #expect(model.storeFailure == .inList(Message.couldNotSave))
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
        #expect(model.storeFailure == .inList(Message.couldNotSave))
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

    // MARK: a change of password

    @Test
    func theKeyringGoesUpBeforeTheCommitAndARefusedCommitIsRetriedByTheSameButton() async throws {
        defer { keychain.delete() }
        let model = try await launched()
        let id = try noted(model, "secret")
        try await locked(model, id: id)
        let sealedUnderOld = try #require(try stored(id)?.blob)
        try refuseWrites()

        #expect(await model.changePassword(typedCurrent: "", new: "pw2") == false)
        // The server is on the new password; this device's row is not.
        #expect(try await keyringVersion() == 2)
        #expect(try stored(id)?.blob == sealedUnderOld, "the refused commit landed")
        #expect(model.changeFailure == Message.changeNotFinished)
        #expect(model.hasPendingCommit)

        try allowWrites()
        #expect(await model.changePassword(typedCurrent: "anything", new: "anything"))
        #expect(!model.hasPendingCommit)
        #expect(model.changeFailure == nil)
        #expect(try await keyringVersion() == 2, "the retry sent the keyring again")
        let blob = try #require(try stored(id)?.blob)
        #expect(blob != sealedUnderOld)
        #expect(throws: (any Error).self) { try NotesCrypto.unlockLockedNote(sealedUnderOld, id: id, password: "pw2") }
        _ = try NotesCrypto.unlockLockedNote(blob, id: id, password: "pw2")
    }

    // MARK: setup

    @Test
    func aOneCharacterPasswordSetsUp() async throws {
        defer { keychain.delete() }
        _ = try await launched(password: "a")
    }
}
