import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import SwiftUI

/// No setting (PLAN.md, App).
private let serverURL: URL = {
    guard let url = URL(string: "https://notes.example.com") else {
        preconditionFailure("the server URL literal is a valid URL")
    }
    return url
}()

/// The user-facing failure messages, one copy of each.
enum Message {
    static let noConnection = "Notes can't reach the server. Connect to your tailnet and try again."
    static let accountMissing = "The account is missing on the server. Set up Notes again."
    static let wrongPassword = "That password is incorrect."
    static let couldNotSetUp = "Notes couldn't set up Notes. Try again."
    static let couldNotChangePassword = "Notes couldn't change the password. Try again."
    static let couldNotLock = "Notes couldn't lock the note. Try again."
}

enum Phase {
    case checking
    case noConnection
    case setup
    case unlock(KeyringResponse)
    case ready
}

/// A locked note the session has opened. Memory only: a locked note's
/// plaintext never persists (PLAN.md, Locked note blob), so this map is the
/// only place it lives and process exit is the lock again. `blob` is the
/// stored blob the session is current with: a sync that replaces or removes
/// it invalidates the session (dropStaleSessions).
private struct UnlockedNote {
    let text: String
    let key: LockedNoteKey
    let blob: Data
}

@MainActor
@Observable
final class AppModel {
    private(set) var phase: Phase = .checking
    private(set) var status: SyncStatus = .idle
    private(set) var notes: [Note] = []
    var selectedNoteID: String? {
        didSet { UserDefaults.standard.set(selectedNoteID, forKey: "selectedNoteID") }
    }
    var searchQuery = ""
    private(set) var isWorking = false
    private(set) var actionError: String?
    private var unlockedNotes: [String: UnlockedNote] = [:]

    private var store: LocalStore?
    private var sync: Sync?
    private var debouncedSync: Task<Void, Never>?
    /// One API for the model's life: the fake keeps its file-backed state in
    /// the actor, the URLSession one is stateless.
    private let api = AppModel.makeAPI()

    var selectedNote: Note? {
        notes.first { $0.id == selectedNoteID }
    }

    var visibleNotes: [Note] {
        guard !searchQuery.isEmpty else { return notes }
        // A locked note holds no plaintext to search (the session copy is
        // not searched either), so it never matches; the unfiltered list
        // still shows it.
        return notes.filter { note in
            guard !note.isLocked, let text = note.text else { return false }
            return text.localizedCaseInsensitiveContains(searchQuery)
        }
    }

    /// Silence means healthy: no line for a healthy sync, an offline or a
    /// waiting sync (they resolve on their own).
    var attentionText: String? {
        if case .failed(let message) = status {
            return message
        }
        return nil
    }

    func start() async {
        #if os(macOS)
            // macOS-only workaround (macOS 27.2 measured): swapping the scene
            // content before the window's first paint drops the window
            // entirely. Hold the checking spinner until the window is up, then
            // flip. iOS has no such measured issue and does not pay the second.
            try? await Task.sleep(for: .seconds(1))
        #endif
        guard case .checking = phase else { return }
        if MasterKeychain.load() != nil {
            await enterReady()
        } else {
            await checkServerKeyring()
        }
    }

    func retryConnection() async {
        phase = .checking
        await checkServerKeyring()
    }

    private func checkServerKeyring() async {
        do {
            if let keyring = try await api.getKeyring() {
                phase = .unlock(keyring)
            } else {
                phase = .setup
            }
        } catch {
            phase = .noConnection
        }
    }

    func beginSetup(password: String) async {
        isWorking = true
        defer { isWorking = false }
        actionError = nil
        do {
            let (key, keyring) = try await runCrypto {
                let masterKey = NotesCrypto.generateMasterKey()
                let blob = try NotesCrypto.makeKeyring(masterKey: masterKey, password: password)
                return (masterKey, blob)
            }
            _ = try await api.putKeyring(baseVersion: 0, blob: keyring)
            MasterKeychain.save(key)
            await enterReady()
        } catch NotesAPIError.conflictKeyring {
            await checkServerKeyring()
        } catch NotesAPIError.network {
            actionError = Message.noConnection
        } catch {
            actionError = Message.couldNotSetUp
        }
    }

    func unlock(with password: String) async {
        guard case .unlock(let keyring) = phase else { return }
        isWorking = true
        defer { isWorking = false }
        actionError = nil
        let blob = keyring.blob
        let masterKey: SymmetricKey?
        do {
            masterKey = try await runCrypto {
                try NotesCrypto.unwrapKeyring(blob, password: password)
            }
        } catch {
            masterKey = nil
        }
        guard let masterKey else {
            actionError = Message.wrongPassword
            return
        }
        MasterKeychain.save(masterKey)
        await enterReady()
    }

    func changePassword(currentPassword: String, newPassword: String) async -> String? {
        isWorking = true
        defer { isWorking = false }
        do {
            guard let keyring = try await api.getKeyring() else {
                // Nil means the server has no keyring, not a wrong password.
                return Message.accountMissing
            }
            let blob = keyring.blob
            let updated = try await runCrypto {
                try NotesCrypto.changePassword(
                    blob, currentPassword: currentPassword, newPassword: newPassword
                )
            }
            _ = try await api.putKeyring(baseVersion: keyring.version, blob: updated)
            // Locked notes are sealed under the password itself, not the
            // master key: each one is rewrapped, or the new password would
            // never open it again (no recovery).
            for note in notes where note.isLocked {
                guard let oldBlob = note.blob else {
                    fatalError("locked note \(note.id) has no blob: store bug")
                }
                let rewrapped: Data = try await runCrypto {
                    try NotesCrypto.rewrapLockedNote(
                        oldBlob, id: note.id,
                        currentPassword: currentPassword, newPassword: newPassword
                    )
                }
                try store?.setLockedBlob(id: note.id, blob: rewrapped, now: nowMs())
                // A rewrap makes a fresh note key, so an open session entry
                // must follow it: its next reseal would otherwise seal under
                // a key the blob's wrap no longer holds, and no password
                // could open the note again.
                if unlockedNotes[note.id] != nil {
                    let opened: (text: String, key: LockedNoteKey) = try await runCrypto {
                        try NotesCrypto.unlockLockedNote(rewrapped, id: note.id, password: newPassword)
                    }
                    unlockedNotes[note.id] = UnlockedNote(text: opened.text, key: opened.key, blob: rewrapped)
                }
            }
            return nil
        } catch NotesAPIError.conflictKeyring {
            return "Your password was changed on another device."
        } catch NotesCrypto.Error.authenticationFailed {
            return Message.wrongPassword
        } catch NotesAPIError.network {
            return Message.noConnection
        } catch {
            // A failed rewrap is reported as the failure it is: the password
            // may have changed while a locked note did not, and the caller
            // keeps the sheet open instead of claiming success.
            return Message.couldNotChangePassword
        }
    }

    func createNote() {
        // A second tap on New Note must not pile up empty notes.
        if searchQuery.isEmpty, let newest = notes.first, newest.text == "" {
            selectedNoteID = newest.id
            return
        }
        let id = UUID().uuidString.lowercased()
        do {
            try store?.createNote(id: id, text: "", now: nowMs())
        } catch {
            fatalError("Could not create note: \(error)")
        }
        reloadNotes()
        selectedNoteID = id
    }

    func textChanged(id: String, to text: String) {
        do {
            if let unlocked = unlockedNotes[id] {
                // An open locked note: reseal under its own key, keeping the
                // wrap header (no KDF per keystroke, PLAN.md). The plaintext
                // goes into the session copy, never into store text.
                let sealed = try resealOpenNote(id: id, text: text, key: unlocked.key)
                unlockedNotes[id] = UnlockedNote(text: text, key: unlocked.key, blob: sealed)
            } else {
                try store?.setText(id: id, text: text, now: nowMs())
            }
        } catch {
            fatalError("Could not save note: \(error)")
        }
        reloadNotes()
        scheduleSync()
    }

    /// The editor text of a note: the session copy for an open locked note,
    /// else the store text.
    func editorText(for note: Note) -> String {
        if let unlocked = unlockedNotes[note.id] {
            return unlocked.text
        }
        guard let text = note.text else {
            fatalError("note \(note.id) reached the editor with no session copy and no store text")
        }
        return text
    }

    /// Whether the session holds a locked note open (its session copy exists).
    func isOpen(_ id: String) -> Bool {
        unlockedNotes[id] != nil
    }

    /// Reseals an open locked note's text under its session key into the
    /// store. Resealing is symmetric-only (no KDF), so it stays on the
    /// calling actor like textChanged's other writes. Returns the sealed
    /// blob, which becomes the session's new baseline.
    private func resealOpenNote(id: String, text: String, key: LockedNoteKey) throws -> Data {
        guard let blob = try store?.note(id: id)?.blob else {
            fatalError("open locked note \(id) has no blob: store bug")
        }
        let sealed = try NotesCrypto.resealLockedNote(text, id: id, blob: blob, key: key)
        try store?.setLockedBlob(id: id, blob: sealed, now: nowMs())
        return sealed
    }

    /// Locks an open locked note again without the password: the session
    /// still holds its key, so the editor text reseals under it. A failure
    /// surfaces through the attention bar like any failed sync.
    func relockOpenNote(id: String) async {
        guard let unlocked = unlockedNotes[id] else { return }
        do {
            _ = try resealOpenNote(id: id, text: unlocked.text, key: unlocked.key)
        } catch {
            // Resealing under the held key involves no password, so no
            // authentication failure is possible here.
            status = .failed(Message.couldNotLock)
            return
        }
        // Re-locking an open note closes it: the session copy is the
        // plaintext, and the lock means it leaves memory.
        unlockedNotes[id] = nil
        reloadNotes()
        scheduleSync()
    }

    /// Locks a note with the account password. The password is verified
    /// against the keyring first: a typo must not seal the note under a
    /// password no one can recover. An open locked note goes through
    /// relockOpenNote instead. Returns an error message, or nil on success.
    func lockNote(id: String, password: String) async -> String? {
        isWorking = true
        defer { isWorking = false }
        let blob: Data
        do {
            guard let keyring = try await api.getKeyring() else {
                return Message.accountMissing
            }
            blob = keyring.blob
        } catch {
            return Message.noConnection
        }
        do {
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(blob, password: password) }
        } catch NotesCrypto.Error.authenticationFailed {
            return Message.wrongPassword
        } catch {
            return Message.couldNotLock
        }
        do {
            guard let stored = try store?.note(id: id), let text = stored.text else {
                return nil
            }
            let sealed: (blob: Data, key: LockedNoteKey) = try await runCrypto {
                try NotesCrypto.makeLockedNote(text, id: id, password: password)
            }
            try store?.lockNote(id: id, blob: sealed.blob, now: nowMs())
        } catch {
            return Message.couldNotLock
        }
        reloadNotes()
        scheduleSync()
        return nil
    }

    /// Opens a locked note for this session. Returns an error message, or
    /// nil on success.
    func unlockNote(id: String, password: String) async -> String? {
        isWorking = true
        defer { isWorking = false }
        let blob: Data
        do {
            guard let stored = try store?.note(id: id), let storedBlob = stored.blob else {
                return nil
            }
            blob = storedBlob
        } catch {
            fatalError("Could not read note: \(error)")
        }
        do {
            let opened: (text: String, key: LockedNoteKey) = try await runCrypto {
                try NotesCrypto.unlockLockedNote(blob, id: id, password: password)
            }
            unlockedNotes[id] = UnlockedNote(text: opened.text, key: opened.key, blob: blob)
        } catch is NotesCrypto.Error {
            // Wrong password, a blob moved between notes, tampering: the
            // caller treats them all the same way (LockedNote.swift).
            return Message.wrongPassword
        } catch {
            fatalError("Could not read note: \(error)")
        }
        return nil
    }

    func deleteNote(at offsets: IndexSet) {
        delete(ids: offsets.map { visibleNotes[$0].id })
    }

    func deleteSelected() {
        guard let id = selectedNoteID else { return }
        delete(ids: [id])
    }

    private func delete(ids: [String]) {
        for id in ids {
            do {
                try store?.deleteNote(id: id, now: nowMs())
            } catch {
                fatalError("Could not delete note: \(error)")
            }
        }
        if let selected = selectedNoteID, ids.contains(selected) {
            self.selectedNoteID = nil
        }
        reloadNotes()
        scheduleSync()
    }

    func appBecameActive() {
        if case .noConnection = phase {
            Task { await retryConnection() }
        } else {
            Task { await syncNow() }
        }
    }

    func syncNow() async {
        guard let sync else { return }
        await apply(sync.syncNow())
    }

    private func scheduleSync() {
        debouncedSync?.cancel()
        debouncedSync = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    private func apply(_ newStatus: SyncStatus) async {
        status = newStatus
        dropStaleSessions()
        reloadNotes()
        guard case .needsUnlock = newStatus else { return }
        MasterKeychain.delete()
        store = nil
        sync = nil
        notes = []
        selectedNoteID = nil
        await checkServerKeyring()
    }

    /// Closes a session copy the store no longer backs. A sync can replace
    /// a locked note's blob (another device locked it again), unlock it
    /// remotely, or delete it; the copy's key then seals edits into a blob
    /// whose wrap holds a different key — no password would open the note.
    /// Dropping the copy keeps every path sound: the password reopens the
    /// note from the store's current blob.
    private func dropStaleSessions() {
        for (id, unlocked) in unlockedNotes {
            let current = try? store?.note(id: id)
            if current?.blob != unlocked.blob {
                unlockedNotes[id] = nil
            }
        }
    }

    private func reloadNotes() {
        do {
            notes = try store?.notes() ?? []
        } catch {
            fatalError("Could not read notes: \(error)")
        }
    }

    private func enterReady() async {
        let store = makeStore()
        self.store = store
        sync = Sync(store: store, api: api, masterKey: { MasterKeychain.load() })
        reloadNotes()
        if let saved = UserDefaults.standard.string(forKey: "selectedNoteID"),
            notes.contains(where: { $0.id == saved })
        {
            selectedNoteID = saved
        }
        phase = .ready
        await syncNow()
    }

    private static func makeAPI() -> NotesAPI {
        #if DEBUG
            if UITestHooks.fakeAPIRequested {
                // The temp store directory keys the fake's persisted state too.
                guard let directory = UITestHooks.tempStoreDirectory() else {
                    fatalError("\(UITestHooks.fakeAPIFlag) needs \(UITestHooks.tempStoreFlag) <path>")
                }
                return FakeServerAPI(directory: directory)
            }
        #endif
        return URLSessionNotesAPI(baseURL: serverURL)
    }

    private func makeStore() -> LocalStore {
        #if DEBUG
            if let uiTestDirectory = UITestHooks.tempStoreDirectory() {
                return store(at: uiTestDirectory)
            }
        #endif
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notes", isDirectory: true)
        return store(at: directory)
    }

    private func store(at directory: URL) -> LocalStore {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try LocalStore(path: directory.appendingPathComponent("notes.sqlite"))
        } catch {
            fatalError("Could not open the local store: \(error)")
        }
    }

    /// PBKDF2 takes about a second: keep it off the main actor.
    private nonisolated func runCrypto<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }
}

func nowMs() -> Int {
    Int(Date.now.timeIntervalSince1970 * 1000)
}
