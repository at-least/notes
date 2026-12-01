import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import SwiftUI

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
        "Notes can't change the password. The server has no password set up. "
        + "Notes will return to setup on its next sync."
    static let noKeyringToLock =
        "Notes can't lock the note. The server has no password set up. "
        + "Notes will return to setup on its next sync."
    static let wrongPassword = "That password is incorrect. Try again."
    static let couldNotSetUp = "Notes couldn't set up. Try again."
    static let couldNotChangePassword = "Notes couldn't change the password. Try again."
    /// Change Password's second phase failed: the keyring PUT may already be
    /// through (the new password opens the keyring) while uncommitted notes
    /// stay sealed under the old one.
    ///
    /// The wording holds whether the PUT
    /// landed or not.
    static let changePasswordIncomplete =
        "Notes couldn't finish changing the password. Your locked notes still open with your old password. Try changing it again."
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

/// What a password flow — lockNote, unlockNote, changePassword — did.
///
/// The two `no…` cases say why nothing ran; neither is an error message,
/// and the caller's own UI already covers both.
enum PasswordFlowOutcome {
    /// The flow's work went through: sealed, opened, or changed.
    case done
    /// The flow failed; the string is a `Message` for the form's error line.
    case failed(String)
    /// The store held no note — or none with the text or blob the flow
    /// needs — so nothing was sealed or opened.
    case noNote
    /// The session cache held no verified password, so the cached-password
    /// entry point ran nothing; the caller shows its password prompt.
    case noSessionPassword
}

/// Setup's recovery when its keyring PUT comes back .conflict: another
/// device created the keyring first, and setup's typed password was never
/// verified against anything.
enum SetupConflictRecovery: Equatable {
    /// Unlock against this keyring with the password setup typed.
    case unlockWithTypedPassword(KeyringResponse)
    /// Re-run the server keyring check and let it route the phase.
    case recheckServer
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
    var selectedNoteID: String? {
        didSet {
            // Leaving a note ends its press-scoped states: the sealed
            // note's stay-locked detail and the New Note focus request
            // belong to the view of that note alone.
            if selectedNoteID != oldValue {
                justSealedNoteIDs = []
                pendingAutofocusID = nil
                lockFailure = nil
            }
        }
    }
    var searchQuery = ""
    /// The session's reading mode: preview persists across note switches,
    /// and creating (writing) returns to the editor.
    ///
    /// The toolbar toggle and
    /// the New Note paths share it.
    var showsPreview = false
    /// The note the lock sheet seals.
    ///
    /// Set only when the session holds no
    /// verified password; otherwise lockPressed locks straight away.
    var noteToLock: Note?
    private(set) var isWorking = false
    private(set) var actionError: String?
    /// The failure of the last Lock press, shown where the press happened —
    /// the detail pane of the note it named.
    ///
    /// The list's attention line is off-screen on iPhone
    /// while the detail is up, and it belongs to sync (PLAN.md, Status);
    /// a lock press is not a sync. Keyed by the note: the press's Task can
    /// land after the selection moved.
    private(set) var lockFailure: (id: String, message: String)?
    /// True when the unlock screen is up because a sync reported the device's
    /// key as stale (the password changed on another device), not an ordinary
    /// launch with no key yet.
    private(set) var unlockAfterStaleKey = false
    /// Notes this session sealed.
    ///
    /// Their detail stays on the
    /// locked state until the selection moves, because the lock press
    /// ending back in the editor would read as nothing happening. Opening
    /// removes the note again.
    private var justSealedNoteIDs: Set<String> = []
    /// The note a New Note press wants focused.
    ///
    /// A reused empty
    /// note is clean, so the editor's own dirty-and-empty rule alone would
    /// leave it unfocused. Selecting a note from the list never sets this.
    private(set) var pendingAutofocusID: String?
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
    private let api: NotesAPI
    /// The directory the store opens in, or nil for the app's Application
    /// Support folder — a UI test hands in its per-test temp directory.
    private let storeDirectory: URL?
    private let keychain: MasterKeychain

    /// The dependencies are given, not taken: NotesApp, the composition
    /// root, builds the API, store location and keychain from the launch's
    /// UI-test hooks, and nothing below it branches on them.
    init(api: NotesAPI, storeDirectory: URL?, keychain: MasterKeychain) {
        self.api = api
        self.storeDirectory = storeDirectory
        self.keychain = keychain
    }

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
        switch status {
        case .failed(let message), .retrying(let message):
            return message
        default:
            return nil
        }
    }

    /// Whether the attention line speaks in the error voice: red where the
    /// user must act or the sync stopped; a self-healing failure (the
    /// server had a problem, the next trigger retries) renders in the
    /// secondary voice, beside the undo offer.
    var attentionNeedsAction: Bool {
        if case .failed = status { return true }
        return false
    }

    func start() async {
        #if os(macOS)
            // macOS 27.2 measured: a scene content swap before the window's
            // first paint drops the window entirely. The launch's routing
            // (Keychain, store, and — with no key yet — the keyring
            // round-trip) overlaps the one-second hold; only the phase flip
            // waits for it. iOS has no such measured issue and pays no hold.
            async let destination = routeLaunch()
            try? await Task.sleep(for: .seconds(1))
            if let destination = await destination {
                await enter(destination)
            }
        #else
            if let destination = await routeLaunch() {
                await enter(destination)
            }
        #endif
    }

    /// Where the launch routes.
    private enum LaunchDestination {
        case ready
        case unlock(KeyringResponse)
        case setup
        case noConnection
    }

    /// The launch's routing: prepares the ready state and returns where the
    /// phase goes.
    ///
    /// The preparation (store, sync engine, notes,
    /// selection) may run before the window's first paint; the phase flip
    /// is start's, and on macOS it waits for the paint hold. Nil when the
    /// phase already left .checking.
    private func routeLaunch() async -> LaunchDestination? {
        guard case .checking = phase else { return nil }
        if keychain.load() != nil {
            prepareReady()
            return .ready
        }
        do {
            if case .present(let keyring) = try await api.getKeyring() {
                return .unlock(keyring)
            }
            return .setup
        } catch {
            return .noConnection
        }
    }

    /// Applies a launch destination: the one scene-content swap, held past
    /// the first paint on macOS (see start).
    private func enter(_ destination: LaunchDestination) async {
        switch destination {
        case .ready:
            phase = .ready
            await syncNow()
        case .unlock(let keyring):
            phase = .unlock(keyring)
        case .setup:
            phase = .setup
        case .noConnection:
            phase = .noConnection
        }
    }

    /// Rechecks under the no-connection screen.
    ///
    /// The phase stays .noConnection while the check runs: a flip to
    /// .checking would render the spinner in its place and bring the screen
    /// back on every retry — a flicker every 5 s for as long as the tailnet
    /// is down.
    func retryConnection() async {
        await routePhaseFromServerKeyring()
    }

    /// Reads the server keyring and routes the phase by it: a keyring asks
    /// for the unlock screen, none asks for setup, an unreachable server
    /// for the connection screen.
    private func routePhaseFromServerKeyring() async {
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
                keychain.save(key)
                // The keyring was created with this password: verified by
                // construction, so it joins the session cache like any other
                // verified entry.
                sessionPassword = password
                await enterReady()
            case .conflict:
                // A successful unlock caches the typed password for the
                // session; only a failed unlock falls back to the unlock
                // screen (its error shows there).
                switch Self.setupConflictRecovery(existingKeyring: try? await api.getKeyring()) {
                case .unlockWithTypedPassword(let existing):
                    phase = .unlock(existing)
                    await unlock(with: password)
                case .recheckServer:
                    await routePhaseFromServerKeyring()
                }
            }
        } catch NotesAPIError.network {
            actionError = Message.noConnection
        } catch {
            actionError = Message.couldNotSetUp
        }
    }

    /// The recovery for a keyring PUT that conflicted, as a function of the
    /// values alone: what the re-read of the server keyring produced, nil
    /// when the read itself failed.
    static func setupConflictRecovery(existingKeyring: KeyringState?) -> SetupConflictRecovery {
        if case .present(let existing) = existingKeyring {
            return .unlockWithTypedPassword(existing)
        }
        return .recheckServer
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
        keychain.save(masterKey)
        // The password is verified: it joins the session cache, so the
        // locked-note flows stop prompting until the process ends.
        sessionPassword = password
        await enterReady()
    }

    func changePassword(currentPassword: String, newPassword: String) async -> PasswordFlowOutcome {
        isWorking = true
        defer { isWorking = false }
        // Phase 1, nothing sent or stored yet: read the keyring, verify the
        // current password against it, rewrap every locked note in memory.
        // Any failure here leaves the old password working everywhere.
        let keyring: KeyringResponse
        let updated: Data
        let rewrapped: [(id: String, blob: Data, opened: (text: String, key: LockedNoteKey)?)]
        do {
            guard case .present(let fetched) = try await api.getKeyring() else {
                return .failed(Message.noKeyringToChangePassword)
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
                return .failed(Message.wrongPassword)
            }
            // Locked notes are sealed under the password itself, not the
            // master key: each one is rewrapped in memory, or the new
            // password would never open it again (no recovery).
            rewrapped = try await rewrapLockedNotes(
                notes.filter(\.isLocked), currentPassword: currentPassword, newPassword: newPassword
            )
        } catch NotesAPIError.network {
            return .failed(Message.noConnection)
        } catch {
            // The password may have changed on another device while a locked
            // note did not: report the failure, the caller keeps the sheet open.
            return .failed(Message.couldNotChangePassword)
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
                return .done
            case .conflict:
                // Another device changed the password first: the cache may hold
                // that older password, so it is dropped rather than trusted.
                sessionPassword = nil
                return .failed(
                    "Your password was changed on another device. Enter that password to continue."
                )
            }
        } catch NotesAPIError.network {
            return .failed(Message.noConnection)
        } catch {
            return .failed(Message.changePasswordIncomplete)
        }
    }

    /// Change Password with the session's verified password — no current
    /// field.
    ///
    /// The keyring still verifies it; a stale cache fails with
    /// wrongPassword and is dropped, so the form's current field returns.
    /// The caller checks hasSessionPassword first; if the cache drops
    /// anyway, the answer is .noSessionPassword and nothing was sent —
    /// never a silent success.
    func changePassword(newPassword: String) async -> PasswordFlowOutcome {
        guard let currentPassword = sessionPassword else { return .noSessionPassword }
        let outcome = await changePassword(currentPassword: currentPassword, newPassword: newPassword)
        if case .failed(let message) = outcome, message == Message.wrongPassword {
            sessionPassword = nil
        }
        return outcome
    }

    /// Creates a note, or reuses the newest one when it is a clean empty
    /// note, and returns the id it left selected.
    func createNote() -> String {
        // The new note must be visible: an active search would filter it out
        // and break the empty-note reuse guard below.
        searchQuery = ""
        if let newest = notes.first, newest.text == "" {
            selectedNoteID = newest.id
            return newest.id
        }
        let id = UUID().uuidString.lowercased()
        do {
            try store?.createNote(id: id, text: "", now: nowMs())
        } catch {
            fatalError("Could not create note: \(error)")
        }
        reloadNotes()
        selectedNoteID = id
        return id
    }

    /// The New Note button and command's shared path.
    ///
    /// Creating is writing:
    /// the editor opens even while the session is reading in preview. The
    /// press also leaves the focus request: a reused empty note is clean,
    /// so the editor's own rule would leave the keyboard down.
    func startNewNote() {
        showsPreview = false
        pendingAutofocusID = createNote()
    }

    /// The Lock button and command's shared path.
    ///
    /// An open session copy locks
    /// again with its held key; a verified session password locks straight
    /// away — no sheet, no confirm (locking is reversible, and the keyring
    /// still verifies the password); otherwise the lock sheet opens.
    func lockPressed(for note: Note) {
        lockFailure = nil
        if isOpen(note.id) {
            Task { await relockOpenNote(id: note.id) }
        } else if hasSessionPassword {
            Task {
                switch await lockNote(id: note.id) {
                case .done:
                    break
                case .failed(let error):
                    // A failure says nothing was sealed: the note stays
                    // unlocked, and the detail pane — where the press
                    // happened — says so. A dropped cache brings the lock
                    // sheet back on the next press.
                    lockFailure = (note.id, error)
                case .noNote:
                    break
                case .noSessionPassword:
                    // The cache dropped since the check above: the lock
                    // sheet is the press's answer, as in the branch beside it.
                    noteToLock = note
                }
            }
        } else {
            noteToLock = note
        }
    }

    /// Stores a plain note's text.
    ///
    /// An open locked note goes
    /// through saveOpenLockedNote instead — its text is never stored as
    /// text.
    func saveText(id: String, to text: String) {
        do {
            try store?.setText(id: id, text: text, now: nowMs())
        } catch {
            fatalError("Could not save note: \(error)")
        }
        reloadNotes()
        scheduleSync()
    }

    /// Saves an open locked note's text: never as text — the blob reseals
    /// under the session's held key (the wrap header's key again, no KDF
    /// per keystroke, PLAN.md) and the session copy takes the sealed blob.
    func saveOpenLockedNote(id: String, to text: String) {
        guard let unlocked = unlockedNotes[id] else {
            fatalError("open locked note \(id) has no session copy: caller bug")
        }
        do {
            let sealed = try resealOpenNote(id: id, text: text, key: unlocked.key)
            unlockedNotes[id] = UnlockedNote(text: text, key: unlocked.key, blob: sealed)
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

    /// True while the selection sits on a note this session sealed and has
    /// not opened again: its detail shows the locked state with an Unlock
    /// press instead of opening itself.
    func wasJustSealed(_ id: String) -> Bool {
        justSealedNoteIDs.contains(id)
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
        guard let unlocked = unlockedNotes[id] else {
            // The session copy can drop between lockPressed's isOpen check
            // and this Task's run: the press reports like the failed seal
            // beside it instead of doing nothing.
            lockFailure = (id, Message.couldNotLock)
            return
        }
        do {
            _ = try resealOpenNote(id: id, text: unlocked.text, key: unlocked.key)
        } catch {
            // Resealing under the held key involves no password, so no
            // authentication failure is possible here.
            lockFailure = (id, Message.couldNotLock)
            return
        }
        unlockedNotes[id] = nil
        // The seal's result should show, exactly as for a first-time lock.
        justSealedNoteIDs.insert(id)
        reloadNotes()
        scheduleSync()
    }

    /// The password is verified against the keyring first: a typo must not
    /// seal the note under a password no one can recover.
    ///
    /// An open locked
    /// note goes through relockOpenNote instead.
    func lockNote(id: String, password: String) async -> PasswordFlowOutcome {
        isWorking = true
        defer { isWorking = false }
        let blob: Data
        do {
            guard case .present(let keyring) = try await api.getKeyring() else {
                return .failed(Message.noKeyringToLock)
            }
            blob = keyring.blob
        } catch {
            return .failed(Message.noConnectionToLock)
        }
        do {
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(blob, password: password) }
        } catch NotesCrypto.Error.authenticationFailed {
            return .failed(Message.wrongPassword)
        } catch {
            return .failed(Message.couldNotLock)
        }
        do {
            guard let stored = try store?.note(id: id), let text = stored.text else {
                return .noNote
            }
            // Only the blob is kept: a locked note's key lives in the wrap,
            // not in the session.
            let sealedBlob = try await runCrypto {
                try NotesCrypto.makeLockedNote(text, id: id, password: password)
            }.blob
            try store?.lockNote(id: id, blob: sealedBlob, now: nowMs())
        } catch {
            return .failed(Message.couldNotLock)
        }
        // The keyring verified the password: it joins the session cache.
        sessionPassword = password
        // The seal's result should show: the detail stays on the locked
        // state instead of reopening the note this press just sealed.
        justSealedNoteIDs.insert(id)
        reloadNotes()
        scheduleSync()
        return .done
    }

    /// Locks with the session's cached password — no prompt.
    ///
    /// The caller checks hasSessionPassword first; if the cache drops
    /// anyway, the answer is .noSessionPassword and nothing ran — never a
    /// silent success.
    func lockNote(id: String) async -> PasswordFlowOutcome {
        guard let password = sessionPassword else { return .noSessionPassword }
        let outcome = await lockNote(id: id, password: password)
        // A network or server failure says nothing about the password; only
        // a failed verification makes the cache stale, and dropping it
        // brings the prompt back.
        if case .failed(let message) = outcome, message == Message.wrongPassword {
            sessionPassword = nil
        }
        return outcome
    }

    func unlockNote(id: String, password: String) async -> PasswordFlowOutcome {
        isWorking = true
        defer { isWorking = false }
        let blob: Data
        do {
            guard let stored = try store?.note(id: id), let storedBlob = stored.blob else {
                return .noNote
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
            justSealedNoteIDs.remove(id)
        } catch is NotesCrypto.Error {
            // Wrong password, a blob moved between notes, tampering: the
            // caller treats them all the same way (LockedNote.swift).
            return .failed(Message.wrongPassword)
        } catch {
            fatalError("Could not read note: \(error)")
        }
        // The password opened the note: it joins the session cache.
        sessionPassword = password
        return .done
    }

    /// Unlocks with the session's cached password — no prompt, and the ~1 s
    /// KDF shows as the caller's working state.
    ///
    /// The caller checks hasSessionPassword first; if the cache drops
    /// anyway, the answer is .noSessionPassword and nothing ran — never a
    /// silent success.
    func unlockNote(id: String) async -> PasswordFlowOutcome {
        guard let password = sessionPassword else { return .noSessionPassword }
        let outcome = await unlockNote(id: id, password: password)
        // Any failed decryption means the cache no longer opens the blob
        // (the password changed on another device), so it is dropped and
        // the detail's prompt comes back.
        if case .failed = outcome {
            sessionPassword = nil
        }
        return outcome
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
        var deletedSelectionIndex: Int?
        if let selected = selectedNoteID, ids.contains(selected) {
            lastDeletedSelection = selected
            deletedSelectionIndex = visibleNotes.firstIndex { $0.id == selected }
            self.selectedNoteID = nil
        }
        reloadNotes()
        #if os(macOS)
            // The next note takes the selection: a delete is mid-flow, and
            // an empty detail would cost a click to continue reading.
            // (iPhone keeps the list foremost — PLAN.md, App.)
            if let index = deletedSelectionIndex, !visibleNotes.isEmpty {
                selectedNoteID = visibleNotes[min(index, visibleNotes.count - 1)].id
            }
        #endif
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
        await handleSyncStatus(sync.syncNow())
    }

    private func scheduleSync() {
        debouncedSync?.cancel()
        debouncedSync = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    /// A sync's outcome lands here: session copies the store no longer
    /// backs are dropped, the notes reload over whatever the store now
    /// holds — and a stale key tears the device's access down instead.
    private func handleSyncStatus(_ newStatus: SyncStatus) async {
        status = newStatus
        guard case .needsUnlock = newStatus else {
            dropStaleSessions()
            reloadNotes()
            return
        }
        await resetForStaleKey()
    }

    /// The device's key no longer opens the server's keyring (the password
    /// changed on another device): the cached password is stale with it,
    /// the Keychain key is deleted, and store, sync and notes go with it —
    /// the unlock screen re-routes from the server's keyring check.
    ///
    /// The reads the ordinary status path takes are skipped: their results
    /// would only feed the teardown.
    private func resetForStaleKey() async {
        unlockAfterStaleKey = true
        sessionPassword = nil
        keychain.delete()
        store = nil
        sync = nil
        notes = []
        selectedNoteID = nil
        await routePhaseFromServerKeyring()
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
        prepareReady()
        phase = .ready
        await syncNow()
    }

    /// Everything enterReady does but the phase flip and the sync: store,
    /// sync engine, notes, and the launch selection — safe to run while the
    /// phase still reads .checking (see start's paint hold).
    private func prepareReady() {
        let store = makeStore()
        self.store = store
        let keychain = self.keychain
        sync = Sync(store: store, api: api, masterKey: { keychain.load() })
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
    }

    private func makeStore() -> LocalStore {
        let directory =
            storeDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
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

    /// Rewraps every locked note under the new password, side by side.
    ///
    /// Each is an
    /// independent KDF, and serial awaits would hold the form on a bare
    /// spinner for about a second per note. The results keep the notes'
    /// order, each with its reopened session content when the session held
    /// one.
    private func rewrapLockedNotes(
        _ notes: [Note], currentPassword: String, newPassword: String
    ) async throws -> [(id: String, blob: Data, opened: (text: String, key: LockedNoteKey)?)] {
        try await withThrowingTaskGroup(of: (Int, Data, (text: String, key: LockedNoteKey)?).self) {
            group in
            for (index, note) in notes.enumerated() {
                guard let oldBlob = note.blob else {
                    fatalError("locked note \(note.id) has no blob: store bug")
                }
                // The session-copy check reads on the main actor; the KDFs
                // run detached below.
                let wasOpen = unlockedNotes[note.id] != nil
                group.addTask {
                    let newBlob = try await self.runCrypto {
                        try NotesCrypto.rewrapLockedNote(
                            oldBlob, id: note.id,
                            currentPassword: currentPassword, newPassword: newPassword
                        )
                    }
                    // A rewrap makes a fresh note key, so an open session copy
                    // must follow it: its next reseal would otherwise seal under
                    // a key the blob's wrap no longer holds, and no password
                    // could open the note again.
                    let opened = try await self.runCrypto {
                        try NotesCrypto.unlockLockedNote(newBlob, id: note.id, password: newPassword)
                    }
                    return (index, newBlob, wasOpen ? opened : nil)
                }
            }
            // Every index is submitted, and the group either completes them
            // all or throws: the lookup cannot miss.
            var byIndex: [Int: (Data, (text: String, key: LockedNoteKey)?)] = [:]
            for try await (index, blob, opened) in group {
                byIndex[index] = (blob, opened)
            }
            return notes.indices.map { index in
                guard let (blob, opened) = byIndex[index] else {
                    fatalError("rewrap of note \(notes[index].id) produced no result: task group bug")
                }
                return (id: notes[index].id, blob: blob, opened: opened)
            }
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
