import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import Observation
import os

private let storeLog = Logger(subsystem: "com.newlix.notesapp", category: "store")

/// Every sentence the app's screens show (CLAUDE.md, Conventions): the
/// flows compare the case, the views show `text`.
enum Message: Equatable {
    case noConnection
    /// The full-screen variant: the app retries itself every five seconds,
    /// so the instruction is not "try again"; the forms' one-shot variant
    /// `noConnection` keeps that.
    case noConnectionScreen
    /// One variant per task: each names the task's failure, never the notes
    /// themselves.
    case noKeyringToChangePassword
    case noKeyringToLock
    case wrongPassword
    case couldNotSetUp
    case couldNotChangePassword
    case couldNotLock
    /// Locking a note needs the server (it verifies the password against the
    /// keyring); the general noConnection message would not say the note
    /// stayed unlocked.
    case noConnectionToLock
    /// The server's keyring does not parse (format, JSON, a field): the
    /// password was never checked, so the verified one stays. Sync says the
    /// same sentence (SyncMessages.keyringUnusable).
    case keyringUnusable
    /// Another device changed the password: the keyring PUT was refused, or
    /// the session's verified password was refused by a note's blob or the
    /// keyring — nobody typed it, so it is never a typing mistake. Also the
    /// unlock screen's prompt when a sync found the device's key stale.
    case changedElsewhere
    /// The commit after an accepted PUT threw: the keyring is on the new
    /// password and this device's locked notes on the old one. The same
    /// button retries the kept commit.
    case changeNotFinished
    /// The locked rows a change left as they were, by their updated times:
    /// they still open under the old password.
    case changedLeftNotes([Int])
    /// The Keychain item could not be read; nothing was deleted. Sync says
    /// the same sentence (SyncMessages.keychainUnreadable).
    case unlockKeychainUnreadable
    /// A note's blob in a format this reader does not know.
    case unlockNoteUnreadable
    /// The unlock screen on a device that holds no key yet.
    case unlockFirstDevicePrompt
    /// The local store refused an edit: the typing stays on screen and the
    /// next change writes it again — so the sentence asks for that, not for
    /// a retry button.
    case couldNotEdit
    /// The local store refused a create, a delete or an undo: each is said
    /// where it happened, and names its own act.
    case couldNotCreate
    case couldNotDelete
    case couldNotUndo
    /// The local store could not be read; the list stays as it was until the
    /// next read.
    case couldNotRead
    /// The local store will not open: the app's one screen until it does. A
    /// store does not heal by itself, so the screen's button re-runs the open
    /// and nothing loops.
    case cantOpenNotes
    case cantOpenNotesDetail
    case tryAgain

    var text: String {
        switch self {
        case .noConnection:
            return "Notes can't reach the server. Connect to your tailnet and try again."
        case .noConnectionScreen:
            return "Connect to your tailnet. Notes will keep trying."
        case .noKeyringToChangePassword:
            return "Notes can't change the password. The server has no password set up. "
                + "Notes will ask you to set one on its next sync."
        case .noKeyringToLock:
            return "Notes can't lock the note. The server has no password set up. "
                + "Notes will ask you to set one on its next sync."
        case .wrongPassword:
            return "That password is incorrect. Try again."
        case .couldNotSetUp:
            return "Notes couldn't set your password. Try again."
        case .couldNotChangePassword:
            return "Notes couldn't change the password. Try again."
        case .couldNotLock:
            return "Notes couldn't lock the note. Try again."
        case .noConnectionToLock:
            return "Notes can't reach the server to lock this note. Connect to your tailnet and try again."
        case .keyringUnusable:
            return "The server's password record is damaged. "
                + "Notes can't sync, lock, unlock or change a password until it is repaired."
        case .changedElsewhere:
            return "Your password was changed on another device. Enter that password to continue."
        case .changeNotFinished:
            return "Notes changed the password on the server, but couldn't update the locked notes on this device. "
                + "They still open with your old password. Try again."
        case .changedLeftNotes(let times):
            return Self.changedLeftNotes(times)
        case .unlockKeychainUnreadable:
            return "Notes can't read its key in the Keychain. Unlock the device and try again."
        case .unlockNoteUnreadable:
            return "Notes can't read this note's lock. Update Notes on this device and try again."
        case .unlockFirstDevicePrompt:
            return "Enter the password you created on your other device."
        case .couldNotEdit:
            return "Notes couldn't save this change. Your next change saves the note."
        case .couldNotCreate:
            return "Notes couldn't create a note."
        case .couldNotDelete:
            return "Notes couldn't delete the note."
        case .couldNotUndo:
            return "Notes couldn't undo the delete."
        case .couldNotRead:
            return "Notes couldn't load your notes. It will try again."
        case .cantOpenNotes:
            return "Can't Open Notes"
        case .cantOpenNotesDetail:
            return "Notes can't open its notes on this device. Restart the device, then try again. "
                + "Notes that finished syncing are safe on the server."
        case .tryAgain:
            return "Try Again"
        }
    }

    /// Whether the sentence says the password itself was refused.
    ///
    /// The verified password leaves the session with it. A network or server
    /// failure says nothing about the password and never drops it (PLAN
    /// "Flows").
    var refusesPassword: Bool {
        self == .wrongPassword || self == .changedElsewhere
    }

    /// Whether the sentence empties the field its password was typed in.
    ///
    /// A typing mistake leaves nothing worth keeping. Every other failure
    /// says nothing about what was typed, so the typing stays.
    var clearsTypedPassword: Bool {
        self == .wrongPassword
    }

    /// A sealed row shows nothing but its updated time, so that is how the
    /// sentence tells the rows apart.
    private static func changedLeftNotes(_ times: [Int]) -> String {
        let sorted = times.sorted()
        let listed = sorted.map { updatedAt($0) }
        let repair = "To move it to the new password, open it with the old password and copy its text into a new note."
        if sorted.count == 1 {
            return "Notes changed the password. One locked note that changed while Notes was working still opens with "
                + "your old password: the one updated \(listed[0]). \(repair)"
        }
        return "Notes changed the password. \(sorted.count) locked notes that changed while Notes was working still open "
            + "with your old password: the ones updated \(listed.joined(separator: ", ")). \(repair)"
    }

    private static func updatedAt(_ ms: Int) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .shortened)
    }
}

enum Phase {
    case checking
    case noConnection
    case setup
    case unlock(KeyringResponse)
    case ready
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

/// What a seal did: the note is locked, or nothing was sealed and nothing
/// is said (the store no longer holds it as a plain note, deleted or locked
/// elsewhere meanwhile, or the device's key was found stale meanwhile), or
/// nothing was sealed and the sentence says why.
private enum SealOutcome: Equatable {
    case sealed
    case gone
    case failed(Message)
}

enum OpenOutcome: Equatable {
    case opened
    case gone
    case failed(Message)
}

/// A locked note the session has opened.
///
/// Memory only: a locked note's
/// plaintext never persists (PLAN.md, Crypto), so this map is the only place
/// it lives and process exit is the lock again. `blob` is the stored blob
/// the copy is current with: every edit is written against it, and a
/// sync that replaces or removes it closes the copy.
struct OpenCopy: Equatable {
    /// The note's content key; a change of password hands the copy the one
    /// its re-wrapped blob was sealed with.
    var key: LockedNoteKey
    var text: String
    var blob: Data

    /// Whether the store still backs the copy.
    ///
    /// The same blob, byte for byte. A failed read (nil) closes it too — the
    /// safe side.
    func isCurrent(with stored: Data?) -> Bool {
        stored == blob
    }
}

/// The last Lock press on a plain note, shown where the press happened.
///
/// That is the detail pane of the note it named. Keyed by the note: the
/// press's Task can land after the selection moved. Nil once the press is
/// over without a failure.
struct LockPress: Equatable {
    let noteID: String
    var working = false
    var failure: Message?
}

/// The lock sheet: the note it seals and its form's indicator and failure
/// line.
///
/// Present while the sheet is up.
struct LockSheet: Identifiable, Equatable {
    let noteID: String
    var working = false
    var failure: Message?
    var id: String { noteID }
}

/// The selected sealed note's detail while no copy of it is open.
struct LockedDetail: Equatable {
    let noteID: String
    /// This session sealed the note and has neither opened it nor moved the
    /// selection off it.
    var justSealed: Bool
    var working = false
    var failure: Message?
}

/// What the list's Undo offers: the last delete's note, and whether that
/// delete cleared the selection (the restore gives it back only then — on
/// macOS the selection has already moved on).
struct UndoOffer: Equatable {
    let note: Note
    let clearedSelection: Bool
}

/// An editor write the store refused: the typed text, kept on screen until a
/// write of that note lands or the note is left.
private struct Unsaved: Equatable {
    let noteID: String
    let text: String
}

/// The store's last refusal and where it is said.
enum StoreFailure: Equatable {
    /// Under the open note, whose refused typing is still on screen.
    case underNote(Message)
    /// In the attention line: a refused create, delete or undo happens at
    /// the list, and a read with no note open is seen there.
    case inList(Message)
}

/// What the list's attention line says: the first of its three sources that
/// stands (PLAN "Status").
enum AttentionLine: Equatable {
    /// The sync's failure or retry sentence. `needsAction`: the user must
    /// act or the sync stopped; false for a self-healing failure (the
    /// server had a problem, the next trigger retries).
    case sync(String, needsAction: Bool)
    /// A refusal the list owns: a create, delete, undo or read.
    case storeFailure(Message)
    /// The undo offer's own sentence.
    case undoOffer

    /// The line for a sync's status, the list's refusal and a standing undo
    /// offer; nil shows no row.
    static func first(status: SyncStatus, listFailure: Message?, undoOffered: Bool) -> AttentionLine? {
        switch status {
        case .failed(let message):
            return .sync(message, needsAction: true)
        case .retrying(let message):
            return .sync(message, needsAction: false)
        case .idle, .needsUnlock:
            break
        }
        if let listFailure {
            return .storeFailure(listFailure)
        }
        return undoOffered ? .undoOffer : nil
    }

    /// Whether the line speaks in the error voice, beside the secondary one
    /// of a self-healing failure and the undo offer.
    var isError: Bool {
        switch self {
        case .sync(_, let needsAction):
            return needsAction
        case .storeFailure:
            return true
        case .undoOffer:
            return false
        }
    }
}

/// One locked row a change of password re-wrapped, with the blob the store
/// must still hold for the new one to land.
private struct RewrappedNote: Sendable {
    let id: String
    let oldBlob: Data
    let newBlob: Data
    /// The key the seal drew, for an open copy that adopts it.
    let key: LockedNoteKey?
}

/// A change whose keyring PUT went through: its re-wrapped blobs are this
/// device's to commit, in one transaction.
private struct PendingChange {
    let current: String
    let new: String
    let notes: [RewrappedNote]
}

@MainActor
@Observable
final class AppModel {
    private(set) var phase: Phase = .checking
    private(set) var status: SyncStatus = .idle
    private(set) var notes: [Note] = []
    var selectedNoteID: String? {
        didSet {
            // Leaving a note ends the states that belonged to its view
            // alone: the sealed note's stay-locked detail, the New Note
            // focus request, and a refused write's kept typing and
            // sentence; and an empty note is discarded. A Lock press's
            // record stays: its line is shown for its note alone, and its
            // in-flight seal still holds the button.
            if selectedNoteID != oldValue {
                lockedDetail = nil
                pendingAutofocusID = nil
                unsaved = nil
                storeFailure = nil
                if let oldValue {
                    discardIfEmpty(oldValue)
                }
                showDetail()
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
    /// The lock sheet: present while it is up.
    ///
    /// Opened when the session holds no verified password, and by a Lock
    /// press whose session password the keyring refused; otherwise pressLock
    /// seals straight away.
    var lockSheet: LockSheet?
    private(set) var lockPress: LockPress?
    /// The unlock screen's prompt: which of its causes put the screen up.
    private(set) var unlockPrompt: Message = .unlockFirstDevicePrompt
    private(set) var lockedDetail: LockedDetail?
    /// The note a New Note press wants focused.
    ///
    /// The press asks for the focus itself: the empty note it finds open
    /// may be clean, when the editor's own dirty-and-empty rule would leave
    /// it unfocused. Selecting a note from the list never sets this.
    private(set) var pendingAutofocusID: String?
    private var openCopies: [String: OpenCopy] = [:]
    /// The account password, verified against the server keyring this session
    /// (first-device setup, app unlock, setup's reuse-the-typed-password
    /// path, a locked-note unlock or seal).
    ///
    /// Memory only, process lifetime:
    /// never persisted, never in the Keychain — the settled point that a
    /// device holding only the Keychain key stays locked out must keep
    /// holding, so the cache dies with the process. Written through
    /// admitPassword and dropVerifiedPassword alone.
    private var verifiedPassword: String?

    /// Whether the session holds a verified password: the locked-note
    /// unlock and seal flows skip their password prompts when it does.
    var hasVerifiedPassword: Bool { verifiedPassword != nil }

    /// Setup's and the app unlock's working state and failure; every other
    /// form keeps its own.
    private(set) var isWorking = false
    private(set) var actionError: Message?
    /// Change Password's form: its indicator and failure line, and a commit
    /// the same button retries.
    private(set) var changeWorking = false
    private(set) var changeFailure: Message?
    private var pendingCommit: PendingChange?
    /// Whether a commit is kept for the form's button to retry, whatever the
    /// fields hold.
    var hasPendingCommit: Bool { pendingCommit != nil }

    /// The Undo offer of the last delete, gone five seconds after it
    /// (PLAN "Status"); a newer delete replaces it.
    ///
    /// The offer and its clock are the model's, so the offer cannot outlive
    /// what it would restore.
    private(set) var undoOffer: UndoOffer?
    private var undoTimer: Task<Void, Never>?
    private var unsaved: Unsaved?
    /// The store's last refusal, said where it happened.
    ///
    /// Cleared by a write that lands and by the selection.
    private(set) var storeFailure: StoreFailure?

    /// The refusal the attention line shows, if it is the list's.
    var listStoreFailure: Message? {
        if case .inList(let message) = storeFailure { return message }
        return nil
    }

    /// The refusal the open note's detail shows, if it is the note's.
    var noteStoreFailure: Message? {
        if case .underNote(let message) = storeFailure { return message }
        return nil
    }

    /// Opened at init, ready or not: the locked-note flows write through it
    /// with no optional chain to answer for a nil store.
    private let store: LocalStore
    private let sync: Sync
    private var debouncedSync: Task<Void, Never>?
    /// One API for the model's life: the fake keeps its file-backed state in
    /// the actor, the URLSession one is stateless.
    private let api: NotesAPI
    private let keychain: MasterKeychain

    /// The dependencies are given, not taken: NotesApp, the composition
    /// root, builds the API, the store's folder and the keychain from the
    /// launch's UI-test hooks, and nothing below it branches on them.
    ///
    /// Throws when the local store will not open: the root shows the one
    /// screen for that.
    init(api: NotesAPI, storeDirectory: URL, keychain: MasterKeychain) throws {
        self.api = api
        self.keychain = keychain
        store = try Self.makeStore(at: storeDirectory)
        // The sync reads the Keychain itself each run. A read that fails is
        // its own end: not "no key", which the app answers by routing as a
        // new device, and never the item's deletion.
        sync = Sync(store: store, api: api, masterKey: { try keychain.masterKey() })
    }

    private static func makeStore(at directory: URL) throws -> LocalStore {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try LocalStore(path: directory.appendingPathComponent("notes.sqlite"))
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

    /// The list's attention line; nil shows no row.
    var attentionLine: AttentionLine? {
        AttentionLine.first(status: status, listFailure: listStoreFailure, undoOffered: undoOffer != nil)
    }

    /// Lock Note is offered exactly when the selected note is plain or open
    /// in the session (the toolbar and the menu share this one rule).
    ///
    /// - Complexity: O(n) in the note count.
    private var canLockSelectedNote: Bool {
        guard let note = selectedNote else { return false }
        return !note.isLocked || isOpen(note.id)
    }

    /// Whether a Lock press is taken now.
    ///
    /// Offered, and no seal in flight or sheet up — a seal in flight holds
    /// the button whichever note is selected, so a press on a second note
    /// cannot run beside it. The buttons are disabled under it, and the
    /// model's guard is its word for them: a second press during a seal
    /// must never report a failure for a seal that succeeded.
    ///
    /// - Complexity: O(n) in the note count.
    var lockNoteEnabled: Bool {
        LockedDecisions.takesLockPress(
            canLock: canLockSelectedNote, pressInFlight: lockPress?.working == true, sheetUp: lockSheet != nil)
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

    /// The launch's routing: prepares the ready state and returns where the
    /// phase goes.
    ///
    /// The preparation (notes, selection) may run before the window's first
    /// paint; the phase flip is start's, and on macOS it waits for the paint
    /// hold. Nil when the phase already left .checking.
    private func routeLaunch() async -> LockedDecisions.LaunchRoute? {
        guard case .checking = phase else { return nil }
        switch LockedDecisions.keychainRoute(keychain.read()) {
        case .ready:
            prepareReady()
            return .ready
        case .askServer(let prompt):
            return await LockedDecisions.keyringRoute(keyring: readKeyring(), prompt: prompt)
        }
    }

    /// The server's keyring; nil when the read failed.
    private func readKeyring() async -> KeyringState? {
        do {
            return try await api.getKeyring()
        } catch {
            return nil
        }
    }

    /// The route of a device with no key: the server's keyring against the
    /// unlock screen's standing prompt (the stale-key one after a teardown).
    private func keyringRoute() async -> LockedDecisions.LaunchRoute {
        await LockedDecisions.keyringRoute(keyring: readKeyring(), prompt: unlockPrompt)
    }

    /// Applies the launch's route: the one scene-content swap, held past the
    /// first paint on macOS (see start).
    ///
    /// Only while the phase still reads .checking: the route was decided
    /// before the hold, and a second is long enough for a teardown to have
    /// moved the app on — the launch's decision never lands over it.
    private func enter(_ route: LockedDecisions.LaunchRoute) async {
        guard case .checking = phase else { return }
        await show(route)
    }

    /// The one writer of the phase from a route.
    private func show(_ route: LockedDecisions.LaunchRoute) async {
        switch route {
        case .ready:
            phase = .ready
            await syncNow()
        case .unlock(let prompt, let keyring):
            unlockPrompt = prompt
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
    /// is down. A failed recheck routes there again, so the screen stays.
    func retryConnection() async {
        await show(keyringRoute())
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
                admitPassword(password)
                await enterReady()
            case .conflict:
                // A successful unlock caches the typed password for the
                // session; only a failed unlock falls back to the unlock
                // screen (its error shows there).
                switch Self.setupConflictRecovery(existingKeyring: try? await api.getKeyring()) {
                case .unlockWithTypedPassword(let existing):
                    await show(.unlock(prompt: unlockPrompt, keyring: existing))
                    await unlock(with: password)
                case .recheckServer:
                    await show(keyringRoute())
                }
            }
        } catch {
            actionError = LockedDecisions.keyringReadFailure(error, unreachable: .noConnection, failed: .couldNotSetUp)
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
        do {
            let masterKey = try await runCrypto {
                try NotesCrypto.unwrapKeyring(keyring.blob, password: password)
            }
            keychain.save(masterKey)
            // The password is verified: it joins the session cache, so the
            // locked-note flows stop prompting until the process ends.
            admitPassword(password)
            await enterReady()
        } catch {
            // A keyring that does not parse says so: no password was checked
            // against it, where a refused wrap is the
            // password's own sentence.
            actionError = LockedDecisions.keyringFailure(error, failed: .wrongPassword)
        }
    }

    // MARK: Change Password

    /// Change Password's submit, the form's one call.
    ///
    /// A kept commit is retried by the same button first; otherwise the
    /// change runs whole: read, decide in memory, send,
    /// commit.
    ///
    /// Both passwords are the form's, typed each time: the session's
    /// verified one is never a source here, since a form that replaces the
    /// password stands on what the person types now, not on one cached
    /// earlier in the session. The form guards an empty field; nothing else
    /// reaches this with one.
    ///
    /// Returns whether the password changed — the form's dismissal is the
    /// success signal. Every other outcome stays in `changeFailure`.
    @discardableResult
    func changePassword(current: String, new: String) async -> Bool {
        guard !changeWorking else { return false }
        changeWorking = true
        defer { changeWorking = false }
        changeFailure = nil
        if let pending = pendingCommit {
            return await commitAndSettle(pending)
        }
        // Phase 1, nothing sent or stored yet: read the keyring, verify the
        // current password against it, rewrap every locked note in memory.
        // Any failure here leaves the old password working everywhere.
        let keyring: KeyringResponse
        do {
            guard case .present(let fetched) = try await api.getKeyring() else {
                changeFailure = .noKeyringToChangePassword
                return false
            }
            keyring = fetched
        } catch {
            changeFailure = LockedDecisions.keyringReadFailure(
                error, unreachable: .noConnection, failed: .couldNotChangePassword)
            return false
        }
        let updated: Data
        do {
            // One function unwraps with the current password (a typo fails
            // here, before anything is rewrapped or sent) and wraps under
            // the new one, so the master key never enters the app's memory.
            updated = try await runCrypto {
                try NotesCrypto.changePassword(keyring.blob, currentPassword: current, newPassword: new)
            }
        } catch {
            // The typed password was refused, not the session's: a typo
            // here leaves the verified one standing.
            changeFailure = LockedDecisions.keyringFailure(error, failed: .couldNotChangePassword)
            return false
        }
        // Locked notes are sealed under the password itself, not the master
        // key: each one is rewrapped in memory, or the new password would
        // never open it again (no recovery).
        let rewrapped: [RewrappedNote]
        do {
            rewrapped = try await rewrapLockedNotes(current: current, new: new)
        } catch {
            // The KDF or a store read. The keyring verified the password, so
            // the cache stays.
            changeFailure = .couldNotChangePassword
            return false
        }
        let pending = PendingChange(current: current, new: new, notes: rewrapped)
        // Phase 2: the keyring first. With the local commit first, a sync in
        // the window would push re-wrapped blobs no keyring opens — lost on
        // every other device; this order's worst case is local.
        do {
            let outcome = try await api.putKeyring(baseVersion: keyring.version, blob: updated)
            switch outcome {
            case .applied:
                return await commitAndSettle(pending)
            case .conflict:
                // Another device changed the password first: the cache may
                // hold that older password, so it is dropped rather than
                // trusted. Nothing committed.
                changeFailure = failing(.changedElsewhere)
                return false
            }
        } catch {
            // The answer is unknown — a lost response may follow a PUT that
            // landed. One read tells: a keyring that opens under the new
            // password took it (one KDF, this path alone). Otherwise nothing
            // landed and the password stays verified.
            guard await keyringTook(new) else {
                changeFailure = LockedDecisions.keyringReadFailure(
                    error, unreachable: .noConnection, failed: .couldNotChangePassword)
                return false
            }
            return await commitAndSettle(pending)
        }
    }

    /// Whether the server's keyring opens under `password`: the one check
    /// after a PUT whose answer was lost.
    private func keyringTook(_ password: String) async -> Bool {
        do {
            guard case .present(let keyring) = try await api.getKeyring() else { return false }
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(keyring.blob, password: password) }
            return true
        } catch {
            return false
        }
    }

    /// Phase 1's notes: every locked row the store holds — the list cache
    /// may miss a row a pull stored since it loaded — rewrapped side by side
    /// in a task group (an independent KDF each; serial awaits would hold
    /// the form on a bare spinner for about a second per note).
    ///
    /// An open copy is sealed from its text alone (one KDF: the seal hands
    /// back the key it drew, so the copy adopts it); a closed note is opened
    /// under the current password and sealed under the new one (two). A
    /// note that does not open under the current password is not in the
    /// result and does not stop the change: the settle names it.
    private func rewrapLockedNotes(current: String, new: String) async throws -> [RewrappedNote] {
        let copies = openCopies
        let locked = try store.notes().filter(\.isLocked)
        return try await withThrowingTaskGroup(of: RewrappedNote?.self) { group in
            for row in locked {
                // A living locked row holds its blob (the store's CHECK).
                guard let oldBlob = row.blob else {
                    preconditionFailure("locked row \(row.id) has no blob")
                }
                // Only a copy current with the row: one a pull moved under
                // (or an edit moved on) would seal its text over another
                // device's blob.
                let copy = copies[row.id].flatMap { $0.blob == oldBlob ? $0 : nil }
                group.addTask {
                    if let copy {
                        let sealed = try await self.runCrypto {
                            try NotesCrypto.makeLockedNote(copy.text, id: row.id, password: new)
                        }
                        return RewrappedNote(id: row.id, oldBlob: oldBlob, newBlob: sealed.blob, key: sealed.key)
                    }
                    let text: String
                    do {
                        text = try await self.runCrypto {
                            try NotesCrypto.unlockLockedNote(oldBlob, id: row.id, password: current).text
                        }
                    } catch NotesCrypto.Error.authenticationFailed, NotesCrypto.Error.unsupportedBlobFormat {
                        return nil
                    }
                    let sealed = try await self.runCrypto {
                        try NotesCrypto.makeLockedNote(text, id: row.id, password: new)
                    }
                    return RewrappedNote(id: row.id, oldBlob: oldBlob, newBlob: sealed.blob, key: nil)
                }
            }
            var rewrapped: [RewrappedNote] = []
            for try await note in group {
                if let note {
                    rewrapped.append(note)
                }
            }
            return rewrapped
        }
    }

    /// Phase 3: the re-wrapped blobs in one transaction.
    ///
    /// Each against the blob the change read, so a row a pull replaced
    /// meanwhile is never overwritten. One transaction, so a throw leaves
    /// exactly one state: the keyring on the new password, this device's
    /// locked notes on the old one. The commit is kept for the same button
    /// to retry with no KDF and no network, and the cache takes the new
    /// password, the keyring being what it is verified against.
    ///
    /// Phase 4 follows: the rows that did not take
    /// a new blob are settled.
    private func commitAndSettle(_ pending: PendingChange) async -> Bool {
        let written: [String]
        do {
            written = try store.replaceLockedBlobs(
                pending.notes.map { BlobChange(id: $0.id, expected: $0.oldBlob, blob: $0.newBlob) }, now: nowMs())
        } catch {
            pendingCommit = pending
            admitPassword(pending.new)
            changeFailure = .changeNotFinished
            return false
        }
        pendingCommit = nil
        for note in pending.notes where written.contains(note.id) {
            // An open copy adopts the fresh key: its next edit must seal
            // under the key the blob's wrap holds.
            if let key = note.key, var copy = openCopies[note.id] {
                copy.key = key
                copy.blob = note.newBlob
                openCopies[note.id] = copy
            }
        }
        admitPassword(pending.new)
        openSelectedDetail()
        reloadNotes()
        let left = await settleLockedRows(written: written, pending: pending)
        reloadNotes()
        changeFailure = left.isEmpty ? nil : .changedLeftNotes(left)
        return left.isEmpty
    }

    /// Phase 4: the locked rows that took no new blob are settled.
    ///
    /// Every locked row the store holds that took no new blob — a row a
    /// pull replaced between the change's read and its commit, one that
    /// arrived in that window, or one the change could not open — is opened
    /// under the current password and sealed under the new one, committed
    /// with its own swap. The keyring was the old password's until this
    /// change's PUT, so every blob sealed elsewhere before it opens under
    /// `current`.
    ///
    /// Returns the updated times of the rows left as they were: one that
    /// does not open is on a third password, and naming it is the one
    /// honest answer.
    private func settleLockedRows(written: [String], pending: PendingChange) async -> [Int] {
        var left: [Int] = []
        for row in notes where row.isLocked && !written.contains(row.id) {
            // A living locked row holds its blob (the store's CHECK).
            guard let blob = row.blob else {
                preconditionFailure("locked row \(row.id) has no blob")
            }
            do {
                let (text, _) = try await runCrypto {
                    try NotesCrypto.unlockLockedNote(blob, id: row.id, password: pending.current)
                }
                let sealed = try await runCrypto {
                    try NotesCrypto.makeLockedNote(text, id: row.id, password: pending.new)
                }
                let landed = try store.replaceLockedBlobs(
                    [BlobChange(id: row.id, expected: blob, blob: sealed.blob)], now: nowMs())
                if landed != [row.id] {
                    // Moved again in the two KDFs: left, like one that does not open.
                    left.append(row.updatedAt)
                } else if var copy = openCopies[row.id] {
                    // A copy edited during the change: it takes the fresh
                    // key, as the commit's copies do.
                    copy.key = sealed.key
                    copy.blob = sealed.blob
                    openCopies[row.id] = copy
                }
            } catch {
                left.append(row.updatedAt)
            }
        }
        return left
    }

    // MARK: Lock

    /// The New Note button and command's shared path (PLAN "App").
    ///
    /// Creating is writing: the editor opens even while the session is
    /// reading in preview, and the search clears because the new note must
    /// be visible — an active search would filter it out. Every empty note
    /// is discarded as it is left, so no other row is left to reuse: the
    /// press creates one and selects it — except when the note open at the
    /// press is itself empty, which stays selected and is asked for the
    /// focus (the store's row is the one the press would create). The focus
    /// request follows the selection, which clears it. Creation is not a
    /// sync trigger; the first keystroke is.
    func newNote() {
        searchQuery = ""
        showsPreview = false
        if let open = selectedNote, open.text == "" {
            pendingAutofocusID = open.id
            return
        }
        let id = UUID().uuidString.lowercased()
        do {
            try store.createNote(id: id, text: "", now: nowMs())
        } catch {
            storeFailure = .inList(.couldNotCreate)
            return
        }
        storeFailure = nil
        reloadNotes()
        selectedNoteID = id
        pendingAutofocusID = id
    }

    /// The note the selection just left, discarded when it is empty and
    /// plain (the store's rule; a locked row holds no text).
    private func discardIfEmpty(_ id: String) {
        do {
            if try store.discardEmptyNote(id: id, now: nowMs()) {
                reloadNotes()
                scheduleSync()
            }
        } catch {
            storeFailure = .inList(.couldNotDelete)
        }
    }

    /// Every empty plain note goes, by the store's rule.
    ///
    /// Each was left: a process ended with one open, or another device left
    /// one. The sync that follows the notes screen's entry pushes the
    /// tombstones.
    private func discardEmptyNotes() {
        for note in notes where note.text == "" {
            discardIfEmpty(note.id)
        }
    }

    /// The Lock button and command's shared path, on the selected note.
    ///
    /// An open session copy locks again at once; a verified session password
    /// seals straight away — no sheet, no confirm: the note reopens under
    /// the same password, and the keyring still verifies it;
    /// otherwise the lock sheet opens. Everything the decision needs is read
    /// before any await, so no state can change under it.
    func pressLock() {
        guard let note = selectedNote, lockNoteEnabled else { return }
        switch LockedDecisions.lockRoute(noteIsOpen: isOpen(note.id), verifiedPassword: verifiedPassword) {
        case .relock:
            // The store already holds the copy's latest blob (every keystroke
            // was sealed into it), so nothing is written: no KDF, no network,
            // and the row keeps its last edit's date.
            openCopies[note.id] = nil
            lockedDetail = LockedDetail(noteID: note.id, justSealed: true)
        case .sheet:
            lockSheet = LockSheet(noteID: note.id)
        case .sealWithVerified(let password):
            lockPress = LockPress(noteID: note.id, working: true)
            Task {
                let outcome = await sealLockedNote(id: note.id, password: password, source: .verified)
                switch outcome {
                case .sealed, .gone:
                    // A failure says nothing was sealed; a seal's result is the just-sealed detail.
                    lockPress = nil
                case .failed(let message):
                    // The session's password refused: nobody typed anything,
                    // so the prompt is the answer — the sheet opens with the
                    // sentence and its field, as a refused Face ID falls back
                    // to the passcode.
                    if message == .changedElsewhere, selectedNoteID == note.id {
                        lockPress = nil
                        lockSheet = LockSheet(noteID: note.id, failure: message)
                    } else {
                        lockPress = LockPress(noteID: note.id, failure: message)
                    }
                }
            }
        }
    }

    /// Seals the plain note `id` under `password`.
    ///
    /// For the press and the sheet alike: the password is verified against
    /// the keyring first — a typo must not seal the note under a password no
    /// one can recover — then the note's key is made, and the store seals
    /// the text it holds at that moment. `source` says whether it was typed
    /// or is the session's verified one, which a refusal tells apart. The
    /// session writes are this function's; where the message shows is the
    /// caller's.
    private func sealLockedNote(
        id: String, password: String, source: LockedDecisions.PasswordSource
    ) async -> SealOutcome {
        let keyring: KeyringResponse
        do {
            guard case .present(let fetched) = try await api.getKeyring() else {
                return .failed(.noKeyringToLock)
            }
            keyring = fetched
        } catch {
            // A transport failure alone says the note stayed unlocked for
            // want of the tailnet; a server error is the lock's own failure.
            return .failed(
                LockedDecisions.keyringReadFailure(error, unreachable: .noConnectionToLock, failed: .couldNotLock))
        }
        do {
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(keyring.blob, password: password) }
        } catch {
            return .failed(failing(LockedDecisions.keyringFailure(error, failed: .couldNotLock, password: source)))
        }
        do {
            let key = try await runCrypto { try NotesCrypto.makeLockedNoteKey(id: id, password: password) }
            // A sync that found the device's key stale while the KDFs ran
            // has taken the notes screen down: the password it verified is
            // the old one, and nothing is sealed under it.
            guard case .ready = phase else { return .gone }
            // The text sealed is the one the store holds now, a pull's or a
            // keystroke's that landed while the KDFs ran included. Only the
            // blob is kept: a locked note's key lives in the wrap, not in
            // the session. A row that is gone, deleted or locked elsewhere
            // meanwhile takes nothing and the sheet leaves.
            let sealed = try store.sealPlainNote(id: id, now: nowMs()) { text in
                try NotesCrypto.sealLockedNote(text, id: id, key: key)
            }
            guard sealed else { return .gone }
        } catch {
            return .failed(.couldNotLock)
        }
        // The keyring verified the password: it joins the session cache.
        admitPassword(password)
        // The seal's result should show: the detail stays on the locked
        // state instead of reopening the note this press just sealed.
        // A selection that moved meanwhile keeps its own
        // detail.
        if selectedNoteID == id {
            lockedDetail = LockedDetail(noteID: id, justSealed: true)
        }
        reloadNotes()
        scheduleSync()
        return .sealed
    }

    /// The lock sheet's Lock: seals with the typed password.
    ///
    /// The sheet leaves once the note is sealed or gone, and stays with the
    /// sentence otherwise.
    func submitLockSheet(password: String) async {
        guard let noteID = lockSheet?.noteID, lockSheet?.working == false else { return }
        lockSheet?.working = true
        lockSheet?.failure = nil
        let outcome = await sealLockedNote(id: noteID, password: password, source: .typed)
        switch outcome {
        case .sealed, .gone:
            lockSheet = nil
        case .failed(let message):
            // The stale-key teardown may have closed the sheet meanwhile:
            // a failure lands only on the sheet still up for this note.
            if lockSheet?.noteID == noteID {
                lockSheet?.working = false
                lockSheet?.failure = message
            }
        }
    }

    // MARK: Open copies and their edits

    /// Stores an editor write.
    ///
    /// An open copy's text is sealed into its blob (never as text — PLAN.md,
    /// Crypto), a plain note's as text. A row that is no longer plain (locked
    /// or deleted since the editor read it) and a row gone from the store
    /// take nothing, and the list and the detail are read again: the screen
    /// shows what the store holds. A refused write keeps the typing on
    /// screen and says so.
    func saveEdit(id: String, to text: String) {
        if openCopies[id] != nil {
            editOpenCopy(id: id, text: text)
        } else {
            do {
                guard try store.note(id: id) != nil, try store.setText(id: id, text: text, now: nowMs()) else {
                    reloadNotes()
                    showDetail()
                    return
                }
                unsaved = nil
                storeFailure = nil
            } catch {
                unsaved = Unsaved(noteID: id, text: text)
                storeFailure = .underNote(.couldNotEdit)
                return
            }
        }
        reloadNotes()
        scheduleSync()
    }

    /// An open copy's keystroke.
    ///
    /// Sealed under the copy's own key with no KDF, and written against the
    /// blob the copy is current with — never the store's, which may be one
    /// a pull just wrote and hold another key. A
    /// write that does not land (a pull
    /// replaced the row since) or a throw closes the copy: the store keeps
    /// the last good blob, the keystroke is dropped, and the detail re-opens
    /// from the store (PLAN "Crypto").
    private func editOpenCopy(id: String, text: String) {
        guard var copy = openCopies[id] else { return }
        do {
            let blob = try NotesCrypto.sealLockedNote(text, id: id, key: copy.key)
            let landed = try store.replaceLockedBlobs(
                [BlobChange(id: id, expected: copy.blob, blob: blob)], now: nowMs())
            guard landed == [id] else {
                closeCopy(id)
                return
            }
            copy.text = text
            copy.blob = blob
            openCopies[id] = copy
        } catch {
            closeCopy(id)
        }
    }

    private func closeCopy(_ id: String) {
        openCopies[id] = nil
        showDetail()
    }

    /// The editor's text for `note`: what the store holds for it — an open
    /// copy's text, the typing a refused write kept, else the list's row,
    /// which every sync reloads.
    ///
    /// So a pull that replaces a clean open note shows here at once, and a
    /// keystroke never writes the old text over the pulled one.
    func editorText(for note: Note) -> String {
        if let copy = openCopies[note.id] {
            return copy.text
        }
        if let unsaved, unsaved.noteID == note.id {
            return unsaved.text
        }
        // A locked row with no copy never reaches the editor (the detail
        // shows the locked state); the empty text covers the one render
        // between a copy closing and the detail turning.
        return note.text ?? ""
    }

    func isOpen(_ id: String) -> Bool {
        openCopies[id] != nil
    }

    // MARK: Unlock

    /// Stands up the selected sealed note's locked detail while no copy of
    /// it is open, and has openSelectedDetail open the note when the session
    /// holds the verified password.
    ///
    /// A detail already standing keeps its own failure or just-sealed state
    /// — a sync that lands changes nothing it shows.
    private func showDetail() {
        guard let id = selectedNoteID, let note = notes.first(where: { $0.id == id }), note.isLocked,
            openCopies[id] == nil
        else { return }
        if let detail = lockedDetail, detail.noteID == id {
            return
        }
        lockedDetail = LockedDetail(noteID: id, justSealed: false)
        openSelectedDetail()
    }

    /// Starts the no-prompt open: the selected sealed note's detail opens
    /// the note with the session's verified password.
    ///
    /// Called wherever a detail is stood up or the
    /// verified password arrives while one stands — a change of password
    /// made from the prompt is the one path from no password to one with
    /// the detail still up.
    private func openSelectedDetail() {
        guard let id = selectedNoteID, let detail = lockedDetail, detail.noteID == id, !detail.working,
            verifiedPassword != nil
        else { return }
        Task { await openLockedNote(id: id) }
    }

    /// Opens the selected sealed note with the typed password — the prompt's
    /// Unlock.
    @discardableResult
    func openLockedNote(id: String, password: String) async -> OpenOutcome {
        await openSelected(id: id, password: password, source: .typed)
    }

    /// Opens the selected sealed note with the session's verified password,
    /// no prompt: the selection's own open and the just-sealed detail's
    /// Unlock.
    @discardableResult
    func openLockedNote(id: String) async -> OpenOutcome {
        guard let password = verifiedPassword else { return .gone }
        return await openSelected(id: id, password: password, source: .verified)
    }

    /// The open both callers share.
    ///
    /// The two differ only in where the password came from. One at a time:
    /// the detail's `working` is the button's disabled state and the model's guard.
    private func openSelected(id: String, password: String, source: LockedDecisions.PasswordSource) async -> OpenOutcome {
        guard var detail = lockedDetail, detail.noteID == id, !detail.working else { return .gone }
        detail.working = true
        detail.failure = nil
        lockedDetail = detail
        let outcome = await open(id: id, password: password, source: source)
        if var detail = lockedDetail, detail.noteID == id {
            detail.working = false
            if case .failed(let message) = outcome {
                detail.failure = message
            }
            lockedDetail = detail
        }
        return outcome
    }

    /// Opens the stored blob of `id` under `password` into a session copy.
    ///
    /// A refusal of the typed password is the prompt's to show; one of the
    /// session's verified password means the password changed on another
    /// device since it was cached, and drops the cache.
    private func open(id: String, password: String, source: LockedDecisions.PasswordSource) async -> OpenOutcome {
        let blob: Data
        do {
            guard let stored = try store.note(id: id), let storedBlob = stored.blob else { return .gone }
            blob = storedBlob
        } catch {
            // A failed read opens nothing and blames no password; the row is
            // read again at the next attempt.
            return .gone
        }
        do {
            let opened = try await runCrypto { try NotesCrypto.unlockLockedNote(blob, id: id, password: password) }
            openCopies[id] = OpenCopy(key: opened.key, text: opened.text, blob: blob)
            // Opening ends the locked detail, just-sealed with it.
            if lockedDetail?.noteID == id {
                lockedDetail = nil
            }
            // The password opened the note: it joins the session cache.
            admitPassword(password)
            return .opened
        } catch {
            return .failed(failing(LockedDecisions.openFailure(error, password: source)))
        }
    }

    // MARK: delete

    /// Deletes one row, the list's swipe, and offers it for Undo for five
    /// seconds.
    ///
    /// The note is read from the store whole before the delete goes through
    /// — text, a sealed blob, edit time and the server version it was based
    /// on — so the Undo writes back exactly that. A deleted selected note
    /// clears the selection; on macOS it moves at once to the note at the
    /// same position in the remaining list (a delete is mid-flow, and an
    /// empty detail would cost a click); iPhone keeps the list foremost
    /// (PLAN "App"). A refused delete leaves the row and says so.
    func delete(_ row: Note) {
        let clearedSelection = selectedNoteID == row.id
        var neighbor: String?
        #if os(macOS)
            neighbor = Self.selectionAfterDelete(
                deletedID: row.id, in: visibleNotes.map(\.id), selectedID: selectedNoteID)
        #endif
        let stored: Note
        do {
            guard let note = try store.note(id: row.id) else {
                // Gone already (removed elsewhere since the list read): the
                // next read shows the list as it is.
                reloadNotes()
                return
            }
            stored = note
            try store.deleteNote(id: row.id, now: nowMs())
        } catch {
            storeFailure = .inList(.couldNotDelete)
            return
        }
        storeFailure = nil
        offerUndo(with: UndoOffer(note: stored, clearedSelection: clearedSelection))
        if clearedSelection {
            selectedNoteID = neighbor
        }
        reloadNotes()
        scheduleSync()
    }

    /// The selection after `deletedID` leaves `visible`: the note at the
    /// same position in the remaining list — the last one when the deleted
    /// was the last — nil when the deleted was not the selection or nothing
    /// remains.
    nonisolated static func selectionAfterDelete(
        deletedID: String, in visible: [String], selectedID: String?
    ) -> String? {
        guard selectedID == deletedID else { return nil }
        let remaining = visible.filter { $0 != deletedID }
        guard !remaining.isEmpty else { return nil }
        let index = visible.firstIndex { $0 == deletedID } ?? 0
        return remaining[min(index, remaining.count - 1)]
    }

    /// The offer and its clock in one place: five seconds, restarted by each
    /// delete, ended by the Undo.
    private func offerUndo(with offer: UndoOffer) {
        undoOffer = offer
        undoTimer?.cancel()
        undoTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.undoOffer = nil
        }
    }

    /// Restores the last delete's note to its exact pre-delete state, the
    /// list's Undo.
    ///
    /// Offline included: the next push uploads the restore (an undelete, or
    /// a create for a never-uploaded note). The deleted note becomes the
    /// selection again only when nothing is selected at the moment of the
    /// Undo. A refused restore keeps the offer for its remaining seconds and
    /// says so in its row.
    func undoDelete() {
        guard let offer = undoOffer else { return }
        do {
            try store.restoreNote(offer.note)
        } catch {
            storeFailure = .inList(.couldNotUndo)
            return
        }
        undoOffer = nil
        undoTimer?.cancel()
        storeFailure = nil
        if selectedNoteID == nil, offer.clearedSelection {
            selectedNoteID = offer.note.id
        }
        reloadNotes()
        scheduleSync()
    }

    /// The app became active: the notes screen syncs, the no-connection
    /// screen rechecks, and the other screens have nothing to sync (PLAN
    /// "When").
    func appBecameActive() {
        switch phase {
        case .ready:
            Task { await syncNow() }
        case .noConnection:
            Task { await retryConnection() }
        case .checking, .setup, .unlock:
            break
        }
    }

    func syncNow() async {
        // A sync is the ready state's. On the unlock and setup screens there
        // are no notes to push, and a sync there reads "no key here" as a
        // stale one and turns the screen's prompt into the stale-key one.
        guard case .ready = phase else { return }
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
    /// backs are closed, the notes reload over whatever the store now
    /// holds — and a stale key tears the device's access down instead.
    private func handleSyncStatus(_ newStatus: SyncStatus) async {
        status = newStatus
        // The two stops that keep the Keychain item (a failed read, an
        // unreadable keyring) landed nothing; the copies are checked all
        // the same, against the store they were current with.
        guard case .needsUnlock = newStatus else {
            reconcileOpenCopies()
            reloadNotes()
            showDetail()
            return
        }
        await resetForStaleKey()
    }

    /// The device's key no longer opens the server's keyring (the password
    /// changed on another device), or the server has none: the cached
    /// password is stale with it, the Keychain key is deleted, and the
    /// notes and copies go with it — the unlock screen re-routes from the
    /// server's keyring check.
    ///
    /// Only this route deletes the item. A Keychain read that failed and a
    /// keyring that does not parse stop the sync with their own sentences
    /// and keep it.
    private func resetForStaleKey() async {
        unlockPrompt = .changedElsewhere
        dropVerifiedPassword()
        keychain.delete()
        // Everything that was the session's goes with it: the copies, the
        // kept commit, the lock sheet (a sheet up at the teardown would
        // re-present on the next notes screen), the undo offer and its
        // clock, the list and the selection (which ends the selected note's
        // own states).
        openCopies = [:]
        pendingCommit = nil
        lockSheet = nil
        undoOffer = nil
        undoTimer?.cancel()
        notes = []
        selectedNoteID = nil
        await show(keyringRoute())
    }

    /// Closes a session copy the store no longer backs.
    ///
    /// A sync can replace
    /// a locked note's blob (another device locked it again), unlock it
    /// remotely, or delete it; the copy's key then seals edits into a blob
    /// whose wrap holds a different key — no password would open the note.
    /// A failed read closes the copy too: the safe side.
    private func reconcileOpenCopies() {
        for (id, copy) in openCopies {
            let stored: Data?
            do {
                stored = try store.note(id: id)?.blob
            } catch {
                storeLog.error("an open copy's row was not read: \(String(describing: error), privacy: .public)")
                stored = nil
            }
            if !copy.isCurrent(with: stored) {
                openCopies[id] = nil
            }
        }
    }

    /// Reads the store into the list; a failed read keeps the list as it was
    /// and says so.
    private func reloadNotes() {
        do {
            notes = try store.notes()
        } catch {
            storeFailure = selectedNoteID == nil ? .inList(.couldNotRead) : .underNote(.couldNotRead)
        }
    }

    private func enterReady() async {
        prepareReady()
        await show(.ready)
    }

    /// Everything enterReady does but the phase flip and the sync: the
    /// notes, the empty ones left behind, and the launch selection — safe to
    /// run while the phase still reads .checking (see start's paint hold).
    private func prepareReady() {
        reloadNotes()
        discardEmptyNotes()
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

    /// A failure's one door: the sentence, with the verified password
    /// dropped when the sentence says the password was refused.
    private func failing(_ message: Message) -> Message {
        if message.refusesPassword {
            dropVerifiedPassword()
        }
        return message
    }

    /// The verified password's two doors (PLAN "Flows"): a seal, an open, a
    /// change that landed, setup and the app unlock admit it.
    private func admitPassword(_ password: String) {
        verifiedPassword = password
    }

    /// Drops the verified password: a refused password, a 409 and a stale
    /// key do — never a network or server failure.
    private func dropVerifiedPassword() {
        verifiedPassword = nil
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
