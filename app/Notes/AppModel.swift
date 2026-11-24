import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import SwiftUI

/// Server URL is a constant (PLAN.md, App). No setting.
private let serverURL = URL(string: "https://notes.example.com")!

enum Phase {
    case checking
    /// The server did not answer the keyring check.
    case noConnection
    /// The server has no keyring: this is the first device.
    case setup
    /// The recovery code generated for the new keyring, shown until saved.
    case setupRecovery(String)
    /// The server has a keyring: this device unlocks with the password or
    /// the recovery code.
    case unlock(KeyringResponse)
    case ready
}

@MainActor
@Observable
final class AppModel {
    private(set) var phase: Phase = .checking
    private(set) var status: SyncStatus = .idle
    private(set) var notes: [Note] = []
    var selectedNoteID: String?
    var searchQuery = ""
    /// PBKDF2 and the keyring requests run off the main actor; screens show
    /// their spinner while this is true.
    private(set) var isWorking = false
    /// The setup and unlock screens show this when their request failed.
    private(set) var actionError: String?

    private var store: LocalStore?
    private var sync: Sync?
    /// The key generated during first-device setup, held until the user
    /// confirms the recovery code is saved and the PUT succeeds.
    private var pendingSetup: (key: SymmetricKey, keyring: Data)?
    private var debouncedSync: Task<Void, Never>?

    var selectedNote: Note? {
        notes.first { $0.id == selectedNoteID }
    }

    var visibleNotes: [Note] {
        guard !searchQuery.isEmpty else { return notes }
        return notes.filter { $0.text.localizedCaseInsensitiveContains(searchQuery) }
    }

    var statusText: String? {
        switch status {
        case .idle: nil
        case .syncing: "Syncing…"
        case .synced: "Synced"
        case .waiting(1): "1 note waiting to sync"
        case .waiting(let count): "\(count) notes waiting to sync"
        case .offline: "Offline"
        case .failed(let message): message
        case .needsUnlock: nil
        }
    }

    /// App launch. The Keychain key short-circuits the server check.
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

    /// No Keychain key: GET /v1/keyring decides between first device and
    /// unlock (PLAN.md, Setup screen).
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

    /// Generates the master key and recovery code and builds the keyring
    /// (two PBKDF2 runs, off the main actor). Next: the recovery code
    /// screen, then confirmRecoverySaved.
    func beginSetup(password: String) async {
        isWorking = true
        defer { isWorking = false }
        actionError = nil
        do {
            let (key, keyring) = try await runCrypto {
                let masterKey = NotesCrypto.generateMasterKey()
                let recoveryCode = NotesCrypto.makeRecoveryCode()
                let blob = try NotesCrypto.makeKeyring(
                    masterKey: masterKey, password: password, recoveryCode: recoveryCode
                )
                return (masterKey, blob)
            }
            pendingSetup = (key, keyring)
            // The code is shown before the PUT so a crash cannot leave a
            // recovery wrap nobody saw (PLAN.md, First device).
            phase = .setupRecovery(NotesCrypto.makeRecoveryCode())
        } catch {
            actionError = "Notes could not set up encryption."
        }
    }

    func confirmRecoverySaved() async {
        guard let pending = pendingSetup else { return }
        isWorking = true
        defer { isWorking = false }
        actionError = nil
        do {
            _ = try await makeAPI().putKeyring(baseVersion: 0, blob: pending.keyring)
            MasterKeychain.save(pending.key)
            pendingSetup = nil
            await enterReady()
        } catch NotesAPIError.conflictKeyring {
            // Another device won: discard the generated key, show unlock.
            pendingSetup = nil
            await checkServerKeyring()
        } catch {
            actionError = "Connect to your tailnet to set up Notes."
        }
    }

    // MARK: Unlock

    /// The password and the recovery code both unwrap the keyring; the app
    /// tries the password first, then the code (PLAN.md, Another device).
    func unlock(with secret: String) async {
        guard case .unlock(let keyring) = phase else { return }
        isWorking = true
        defer { isWorking = false }
        actionError = nil
        let blob = keyring.blob
        let masterKey: SymmetricKey?
        do {
            masterKey = try await runCrypto {
                if let key = try? NotesCrypto.unwrapKeyring(blob, secret: secret, kind: .password) {
                    return key
                }
                return try? NotesCrypto.unwrapKeyring(blob, secret: secret, kind: .recovery)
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

    /// Returns the error message, or nil on success. Wrong secret sends
    /// nothing (PLAN.md, Change Password).
    func changePassword(secret: String, newPassword: String) async -> String? {
        isWorking = true
        defer { isWorking = false }
        let api = makeAPI()
        do {
            guard let keyring = try await api.getKeyring() else {
                return "That password is incorrect."
            }
            let blob = keyring.blob
            let updated = try await runCrypto {
                if let replaced = try? NotesCrypto.changePassword(
                    blob, unlockSecret: secret, kind: .password, newPassword: newPassword
                ) {
                    return replaced
                }
                return try NotesCrypto.changePassword(
                    blob, unlockSecret: secret, kind: .recovery, newPassword: newPassword
                )
            }
            _ = try await api.putKeyring(baseVersion: keyring.version, blob: updated)
            return nil
        } catch NotesAPIError.conflictKeyring {
            return "Your password was changed on another device."
        } catch {
            return "Connect to your tailnet to change your password."
        }
    }

    // MARK: Notes and sync

    func createNote() {
        let id = UUID().uuidString.lowercased()
        do {
            try store?.createNote(id: id, text: "", now: nowMs())
        } catch {
            fatalError("Could not create note: \(error)")
        }
        reloadNotes()
        selectedNoteID = id
    }

    /// The editor writes to the store on every change (PLAN.md, Editing);
    /// only the sync trigger waits 2 s.
    func textChanged(id: String, to text: String) {
        do {
            try store?.setText(id: id, text: text, now: nowMs())
        } catch {
            fatalError("Could not save note: \(error)")
        }
        reloadNotes()
        scheduleSync()
    }

    func deleteNote(at offsets: IndexSet) {
        delete(ids: offsets.map { visibleNotes[$0].id })
    }

    /// The Delete toolbar item in the editor (both platforms).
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

    /// App launch, scenePhase active, pull-to-refresh. The 2 s after an
    /// edit goes through scheduleSync instead.
    func triggerSync() {
        Task { await syncNow() }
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
        // Stale key (PLAN.md): delete the Keychain item, keep the local
        // plaintext, ask to unlock.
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

    /// PBKDF2 at 600,000 iterations takes about a second; keep it off the
    /// main actor. SymmetricKey and Data are both Sendable.
    private nonisolated func runCrypto<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }
}

private func nowMs() -> Int {
    Int(Date.now.timeIntervalSince1970 * 1000)
}
