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

enum Phase {
    case checking
    case noConnection
    case setup
    case unlock(KeyringResponse)
    case ready
}

/// A locked note the session has opened. Memory only: a locked note's
/// plaintext never persists (PLAN.md, Locked note blob), so this map is the
/// only place it lives and process exit is the lock again.
struct UnlockedNote {
    let text: String
    let key: LockedNoteKey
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
    private(set) var unlockedNotes: [String: UnlockedNote] = [:]

    private var store: LocalStore?
    private var sync: Sync?
    private var debouncedSync: Task<Void, Never>?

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

    /// Silence means healthy: no line for a healthy sync.
    var attentionText: String? {
        switch status {
        case .offline: "Offline"
        case .waiting(let count): count == 1 ? "1 note waiting to sync" : "\(count) notes waiting to sync"
        case .failed(let message): message
        case .idle, .synced, .needsUnlock: nil
        }
    }

    func start() async {
        // macOS 27.2: swapping the scene content before the window's first
        // paint drops the window entirely. Hold the checking spinner until
        // the window is up, then flip.
        try? await Task.sleep(for: .seconds(1))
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
            if let keyring = try await makeAPI().getKeyring() {
                phase = .unlock(keyring)
            } else {
                phase = .setup
            }
        } catch {
            phase = .noConnection
        }
    }

    // MARK: First-device setup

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
            _ = try await makeAPI().putKeyring(baseVersion: 0, blob: keyring)
            MasterKeychain.save(key)
            await enterReady()
        } catch NotesAPIError.conflictKeyring {
            await checkServerKeyring()
        } catch {
            actionError = "Connect to your tailnet to set up Notes."
        }
    }

    // MARK: Unlock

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
            actionError = "That password is incorrect."
            return
        }
        MasterKeychain.save(masterKey)
        await enterReady()
    }

    // MARK: Change Password

    func changePassword(currentPassword: String, newPassword: String) async -> String? {
        isWorking = true
        defer { isWorking = false }
        let api = makeAPI()
        do {
            guard let keyring = try await api.getKeyring() else {
                // Nil means the server has no keyring, not a wrong password.
                return "Connect to your tailnet to change your password."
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
                    unlockedNotes[note.id] = UnlockedNote(text: opened.text, key: opened.key)
                }
            }
            return nil
        } catch NotesAPIError.conflictKeyring {
            return "Your password was changed on another device."
        } catch {
            // A failed rewrap is reported as the failure it is: the password
            // may have changed while a locked note did not, and the caller
            // keeps the sheet open instead of claiming success.
            return "Connect to your tailnet to change your password."
        }
    }

    // MARK: Notes and sync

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
                guard let blob = try store?.note(id: id)?.blob else {
                    fatalError("open locked note \(id) has no blob: store bug")
                }
                let sealed = try NotesCrypto.resealLockedNote(text, id: id, blob: blob, key: unlocked.key)
                try store?.setLockedBlob(id: id, blob: sealed, now: nowMs())
                unlockedNotes[id] = UnlockedNote(text: text, key: unlocked.key)
            } else {
                try store?.setText(id: id, text: text, now: nowMs())
            }
        } catch {
            fatalError("Could not save note: \(error)")
        }
        reloadNotes()
        scheduleSync()
    }

    // MARK: Per-note lock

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

    /// Locks a note with the account password. The password is verified
    /// against the keyring first: a typo must not seal the note under a
    /// password no one can recover. Returns an error message, or nil on
    /// success.
    func lockNote(id: String, password: String) async -> String? {
        isWorking = true
        defer { isWorking = false }
        let api = makeAPI()
        do {
            guard let keyring = try await api.getKeyring() else {
                return "Connect to your tailnet to lock this note."
            }
            let blob = keyring.blob
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(blob, password: password) }
        } catch let error as NotesCrypto.Error where error == .authenticationFailed {
            return "That password is incorrect."
        } catch {
            return "Connect to your tailnet to lock this note."
        }
        // The plaintext to seal: the session copy of an open locked note,
        // else the store text of an unlocked one.
        let plainText: String
        if let unlocked = unlockedNotes[id] {
            plainText = unlocked.text
        } else {
            do {
                guard let stored = try store?.note(id: id), let text = stored.text else {
                    return nil
                }
                plainText = text
            } catch {
                fatalError("Could not read note: \(error)")
            }
        }
        do {
            let sealed: (blob: Data, key: LockedNoteKey) = try await runCrypto {
                try NotesCrypto.makeLockedNote(plainText, id: id, password: password)
            }
            if unlockedNotes[id] != nil {
                try store?.setLockedBlob(id: id, blob: sealed.blob, now: nowMs())
            } else {
                try store?.lockNote(id: id, blob: sealed.blob, now: nowMs())
            }
            // Re-locking an open note closes it: the session copy is the
            // plaintext, and the lock means it leaves memory.
            unlockedNotes[id] = nil
        } catch {
            return "Connect to your tailnet to lock this note."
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
            unlockedNotes[id] = UnlockedNote(text: opened.text, key: opened.key)
        } catch is NotesCrypto.Error {
            // Wrong password, a blob moved between notes, tampering: the
            // caller treats them all the same way (LockedNote.swift).
            return "That password is incorrect."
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
        reloadNotes()
        guard case .needsUnlock = newStatus else { return }
        MasterKeychain.delete()
        store = nil
        sync = nil
        notes = []
        selectedNoteID = nil
        await checkServerKeyring()
    }

    private func reloadNotes() {
        do {
            notes = try store?.notes() ?? []
        } catch {
            fatalError("Could not read notes: \(error)")
        }
    }

    // MARK: Wiring

    private func enterReady() async {
        let store = makeStore()
        self.store = store
        sync = Sync(store: store, api: makeAPI(), masterKey: { MasterKeychain.load() })
        reloadNotes()
        if let saved = UserDefaults.standard.string(forKey: "selectedNoteID"),
            notes.contains(where: { $0.id == saved })
        {
            selectedNoteID = saved
        }
        phase = .ready
        await syncNow()
    }

    private func makeAPI() -> NotesAPI {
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
