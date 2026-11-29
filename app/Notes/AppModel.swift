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

enum Message {
    static let noConnection = "Notes can't reach the server. Connect to your tailnet and try again."
    /// The full-screen variant: the app retries itself every five seconds,
    /// so the instruction is not "try again"; the forms' one-shot variant
    /// above keeps that.
    static let noConnectionScreen =
        "Notes can't reach the server. Connect to your tailnet. Notes will keep trying."
    /// One variant per task: each names the task's failure, never the notes
    /// themselves.
    static let noKeyringToChangePassword =
        "Notes can't change the password. No password is set up on the server yet."
    static let noKeyringToLock =
        "Notes can't lock the note. No password is set up on the server yet."
    static let wrongPassword = "That password is incorrect."
    static let couldNotSetUp = "Notes couldn't set up. Try again."
    static let couldNotChangePassword = "Notes couldn't change the password. Try again."
    /// Change Password's second phase failed: the keyring PUT may already be
    /// through (the new password opens the keyring) while uncommitted notes
    /// stay sealed under the old one.
    ///
    /// The wording holds whether the PUT
    /// landed or not.
    static let changePasswordIncomplete =
        "Notes couldn't finish changing the password. Your old password still opens your locked notes."
    static let couldNotLock = "Notes couldn't lock the note. Try again."
    /// Locking a note needs the server (it verifies the password against the
    /// keyring); the general noConnection message would not say the note
    /// stayed unlocked.
    static let noConnectionToLock =
        "Notes can't reach the server to lock this note. Connect to your tailnet and try again."
}

enum Phase {
    case checking
    case noConnection
    case setup
    case unlock(KeyringResponse)
    case ready
}

/// A locked note the session has opened.
///
/// Memory only: a locked note's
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
    var selectedNoteID: String?
    var searchQuery = ""
    /// The session's reading mode: preview persists across note switches,
    /// and creating (writing) returns to the editor.
    ///
    /// The toolbar toggle and
    /// the New Note paths share it.
    var showsPreview = false
    /// The note the password sheet seals.
    ///
    /// Set only when the session holds no
    /// verified password; otherwise lockPressed locks straight away.
    var noteToLock: Note?
    private(set) var isWorking = false
    private(set) var actionError: String?
    /// True when the unlock screen is up because a sync reported the device's
    /// key as stale (the password changed on another device), not an ordinary
    /// launch with no key yet.
    private(set) var unlockAfterStaleKey = false
    private var unlockedNotes: [String: UnlockedNote] = [:]
    /// The account password, verified against the server keyring this session
    /// (first-device setup, app unlock, setup's reuse-the-typed-password
    /// path, a locked-note unlock or seal).
    ///
    /// Memory only, process lifetime:
    /// never persisted, never in the Keychain — the settled point that a
    /// device holding only the Keychain key stays locked out must keep
    /// holding, so the cache dies with the process.
    private var sessionPassword: String?

    /// Whether the session cache holds a verified password: the locked-note
    /// unlock and seal flows skip their password prompts when it does.
    var hasSessionPassword: Bool { sessionPassword != nil }

    private var store: LocalStore?
    private var sync: Sync?
    private var debouncedSync: Task<Void, Never>?
    /// One API for the model's life: the fake keeps its file-backed state in
    /// the actor, the URLSession one is stateless.
    private let api = AppModel.makeAPI()

    /// The note `selectedNoteID` names, or nil when no loaded note has it
    /// (a selection left stale by a delete or a sync).
    ///
    /// - Complexity: O(n) in the note count.
    var selectedNote: Note? {
        notes.first { $0.id == selectedNoteID }
    }

    /// The notes matching `searchQuery`; a locked note never matches.
    ///
    /// - Complexity: O(n) in the note count.
    var visibleNotes: [Note] {
        guard !searchQuery.isEmpty else { return notes }
        // Not even an open session copy's plaintext matches; the unfiltered
        // list still shows the note.
        return notes.filter { note in
            guard !note.isLocked, let text = note.text else { return false }
            return text.localizedCaseInsensitiveContains(searchQuery)
        }
    }

    /// Silence means healthy.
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
            if case .present(let keyring) = try await api.getKeyring() {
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
            let outcome = try await api.putKeyring(baseVersion: 0, blob: keyring)
            switch outcome {
            case .applied:
                MasterKeychain.save(key)
                // The keyring was created with this password: verified by
                // construction, so it joins the session cache like any other
                // verified entry.
                sessionPassword = password
                await enterReady()
            case .conflict:
                // Another device created the keyring first. The typed password
                // was never verified against anything, so try it as the unlock
                // password (a successful unlock caches it for the session); only
                // a failed unlock falls back to the unlock screen (its error
                // shows there).
                if case .present(let existing) = try? await api.getKeyring() {
                    phase = .unlock(existing)
                    await unlock(with: password)
                } else {
                    await checkServerKeyring()
                }
            }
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
        let masterKey = try? await runCrypto {
            try NotesCrypto.unwrapKeyring(keyring.blob, password: password)
        }
        guard let masterKey else {
            actionError = Message.wrongPassword
            return
        }
        MasterKeychain.save(masterKey)
        // The password is verified: it joins the session cache, so the
        // locked-note flows stop prompting until the process ends.
        sessionPassword = password
        await enterReady()
    }

    func changePassword(currentPassword: String, newPassword: String) async -> String? {
        isWorking = true
        defer { isWorking = false }
        // Phase 1, nothing sent or stored yet: read the keyring, verify the
        // current password against it, rewrap every locked note in memory.
        // Any failure here leaves the old password working everywhere.
        let keyring: KeyringResponse
        let updated: Data
        var rewrapped: [(id: String, blob: Data, opened: (text: String, key: LockedNoteKey)?)] = []
        do {
            guard case .present(let fetched) = try await api.getKeyring() else {
                return Message.noKeyringToChangePassword
            }
            keyring = fetched
            // The keyring verifies the current password: a typo fails here,
            // before anything is rewrapped or sent.
            do {
                updated = try await runCrypto {
                    try NotesCrypto.changePassword(
                        keyring.blob, currentPassword: currentPassword, newPassword: newPassword
                    )
                }
            } catch NotesCrypto.Error.authenticationFailed {
                return Message.wrongPassword
            }
            // Locked notes are sealed under the password itself, not the
            // master key: each one is rewrapped in memory, or the new
            // password would never open it again (no recovery).
            for note in notes where note.isLocked {
                guard let oldBlob = note.blob else {
                    fatalError("locked note \(note.id) has no blob: store bug")
                }
                let newBlob: Data = try await runCrypto {
                    try NotesCrypto.rewrapLockedNote(
                        oldBlob, id: note.id,
                        currentPassword: currentPassword, newPassword: newPassword
                    )
                }
                // A rewrap makes a fresh note key, so an open session entry
                // must follow it: its next reseal would otherwise seal under
                // a key the blob's wrap no longer holds, and no password
                // could open the note again.
                let opened: (text: String, key: LockedNoteKey)?
                if unlockedNotes[note.id] != nil {
                    opened = try await runCrypto {
                        try NotesCrypto.unlockLockedNote(newBlob, id: note.id, password: newPassword)
                    }
                } else {
                    opened = nil
                }
                rewrapped.append((note.id, newBlob, opened))
            }
        } catch NotesAPIError.network {
            return Message.noConnection
        } catch {
            // The password may have changed on another device while a locked
            // note did not: report the failure, the caller keeps the sheet open.
            return Message.couldNotChangePassword
        }
        // Phase 2: the keyring PUT, then the local commits.
        do {
            let outcome = try await api.putKeyring(baseVersion: keyring.version, blob: updated)
            switch outcome {
            case .applied:
                for entry in rewrapped {
                    try store?.setLockedBlob(id: entry.id, blob: entry.blob, now: nowMs())
                    if let opened = entry.opened {
                        unlockedNotes[entry.id] = UnlockedNote(
                            text: opened.text, key: opened.key, blob: entry.blob
                        )
                    }
                }
                // The new password is the account password now: the cache moves
                // with it, or the next locked-note flow would meet a prompt (or
                // a wrong-password failure) for a password the user just retired.
                sessionPassword = newPassword
                return nil
            case .conflict:
                // Another device changed the password first: the cache may hold
                // that older password, so it is dropped rather than trusted.
                sessionPassword = nil
                return "Your password was changed on another device. Enter that password to continue."
            }
        } catch NotesAPIError.network {
            return Message.noConnection
        } catch {
            return Message.changePasswordIncomplete
        }
    }

    /// Change Password with the session's verified password — no current
    /// field.
    ///
    /// The keyring still verifies it; a stale cache fails with
    /// wrongPassword and is dropped, so the form's current field returns.
    /// The caller checks hasSessionPassword first, so the no-cache guard
    /// here is a silent no-op it can never reach.
    func changePassword(newPassword: String) async -> String? {
        guard let currentPassword = sessionPassword else { return nil }
        let error = await changePassword(currentPassword: currentPassword, newPassword: newPassword)
        if error == Message.wrongPassword {
            sessionPassword = nil
        }
        return error
    }

    func createNote() {
        // The new note must be visible: an active search would filter it out
        // and break the empty-note reuse guard below.
        searchQuery = ""
        if let newest = notes.first, newest.text == "" {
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

    /// The New Note button and command's shared path.
    ///
    /// Creating is writing:
    /// the editor opens even while the session is reading in preview.
    func startNewNote() {
        showsPreview = false
        createNote()
    }

    /// The Lock button and command's shared path.
    ///
    /// An open session copy locks
    /// again with its held key; a verified session password locks straight
    /// away — no sheet, no confirm (locking is reversible, and the keyring
    /// still verifies the password); otherwise the password sheet opens.
    func lockPressed(for note: Note) {
        if isOpen(note.id) {
            Task { await relockOpenNote(id: note.id) }
        } else if hasSessionPassword {
            Task {
                if let error = await lockNote(id: note.id) {
                    // A failure says nothing was sealed: the note stays
                    // unlocked on the attention line, and a dropped cache
                    // brings the password sheet back on the next press.
                    status = .failed(error)
                }
            }
        } else {
            noteToLock = note
        }
    }

    func saveText(id: String, to text: String) {
        do {
            if let unlocked = unlockedNotes[id] {
                // The plaintext goes into the session copy, never into store
                // text; resealing keeps the wrap header (no KDF per keystroke,
                // PLAN.md).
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

    func editorText(for note: Note) -> String {
        if let unlocked = unlockedNotes[note.id] {
            return unlocked.text
        }
        guard let text = note.text else {
            fatalError("note \(note.id) reached the editor with no session copy and no store text")
        }
        return text
    }

    func isOpen(_ id: String) -> Bool {
        unlockedNotes[id] != nil
    }

    /// Resealing is symmetric-only (no KDF), so it stays on the calling
    /// actor like textChanged's other writes.
    private func resealOpenNote(id: String, text: String, key: LockedNoteKey) throws -> Data {
        guard let blob = try store?.note(id: id)?.blob else {
            fatalError("open locked note \(id) has no blob: store bug")
        }
        let sealed = try NotesCrypto.resealLockedNote(text, id: id, blob: blob, key: key)
        try store?.setLockedBlob(id: id, blob: sealed, now: nowMs())
        return sealed
    }

    /// Locks an open locked note again without the password: the session
    /// still holds its key.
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
        unlockedNotes[id] = nil
        reloadNotes()
        scheduleSync()
    }

    /// The password is verified against the keyring first: a typo must not
    /// seal the note under a password no one can recover.
    ///
    /// An open locked
    /// note goes through relockOpenNote instead.
    func lockNote(id: String, password: String) async -> String? {
        isWorking = true
        defer { isWorking = false }
        let blob: Data
        do {
            guard case .present(let keyring) = try await api.getKeyring() else {
                return Message.noKeyringToLock
            }
            blob = keyring.blob
        } catch {
            return Message.noConnectionToLock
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
            // Only the blob is kept: a locked note's key lives in the wrap,
            // not in the session.
            let sealedBlob = try await runCrypto {
                try NotesCrypto.makeLockedNote(text, id: id, password: password)
            }.blob
            try store?.lockNote(id: id, blob: sealedBlob, now: nowMs())
        } catch {
            return Message.couldNotLock
        }
        // The keyring verified the password: it joins the session cache.
        sessionPassword = password
        reloadNotes()
        scheduleSync()
        return nil
    }

    /// Locks with the session's cached password — no prompt.
    ///
    /// The caller
    /// checks hasSessionPassword first, so the no-cache guard here is a
    /// silent no-op it can never reach.
    func lockNote(id: String) async -> String? {
        guard let password = sessionPassword else { return nil }
        let error = await lockNote(id: id, password: password)
        // A network or server failure says nothing about the password; only
        // a failed verification makes the cache stale, and dropping it
        // brings the prompt back.
        if error == Message.wrongPassword {
            sessionPassword = nil
        }
        return error
    }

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
        // The password opened the note: it joins the session cache.
        sessionPassword = password
        return nil
    }

    /// Unlocks with the session's cached password — no prompt, and the ~1 s
    /// KDF shows as the caller's working state.
    ///
    /// The caller checks
    /// hasSessionPassword first, so the no-cache guard here is a silent
    /// no-op it can never reach.
    func unlockNote(id: String) async -> String? {
        guard let password = sessionPassword else { return nil }
        let error = await unlockNote(id: id, password: password)
        // Any failure is a failed decryption: the cache no longer opens the
        // blob (the password changed on another device), so it is dropped
        // and the detail's prompt comes back.
        if error != nil {
            sessionPassword = nil
        }
        return error
    }

    /// The notes of the last delete, captured whole before the delete went
    /// through; undoDelete writes them back.
    ///
    /// A newer delete replaces these.
    private var lastDeleted: [Note] = []
    private var lastDeletedSelection: String?

    func deleteNote(at offsets: IndexSet) {
        let ids = offsets.map { visibleNotes[$0].id }
        var captured: [Note] = []
        for id in ids {
            do {
                guard let note = try store?.note(id: id) else {
                    fatalError("Deleting note \(id) that is not in the store")
                }
                captured.append(note)
                try store?.deleteNote(id: id, now: nowMs())
            } catch {
                fatalError("Could not delete note: \(error)")
            }
        }
        lastDeleted = captured
        lastDeletedSelection = nil
        if let selected = selectedNoteID, ids.contains(selected) {
            lastDeletedSelection = selected
            self.selectedNoteID = nil
        }
        reloadNotes()
        scheduleSync()
    }

    /// Restores the last delete's notes to their exact pre-delete state, the
    /// list's five-second Undo offer.
    ///
    /// Offline included: the next push
    /// uploads the restore (an undelete, or a create for a never-uploaded
    /// note). No-op once a newer delete replaced the capture.
    func undoDelete() {
        guard let store, !lastDeleted.isEmpty else { return }
        for note in lastDeleted {
            do {
                try store.restoreNote(note)
            } catch {
                fatalError("Could not restore note: \(error)")
            }
        }
        if selectedNoteID == nil, let cleared = lastDeletedSelection {
            selectedNoteID = cleared
        }
        lastDeleted = []
        lastDeletedSelection = nil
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
        unlockAfterStaleKey = true
        // The stale key means the password changed on another device: the
        // cached password is stale with it.
        sessionPassword = nil
        MasterKeychain.delete()
        store = nil
        sync = nil
        notes = []
        selectedNoteID = nil
        await checkServerKeyring()
    }

    /// Closes a session copy the store no longer backs.
    ///
    /// A sync can replace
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
        #if os(macOS)
            // The launch's most common intent is the newest note; without a
            // selection the detail pane sits empty until a row is chosen.
            // iPhone keeps the list foremost: auto-pushing the editor there
            // adds a Back press.
            if selectedNoteID == nil {
                selectedNoteID = notes.first?.id
            }
        #endif
        phase = .ready
        await syncNow()
    }

    private static func makeAPI() -> NotesAPI {
        #if DEBUG
            if UITestHooks.isFakeAPIRequested {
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
                return makeStore(at: uiTestDirectory)
            }
        #endif
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notes", isDirectory: true)
        return makeStore(at: directory)
    }

    private func makeStore(at directory: URL) -> LocalStore {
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
