import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import Observation
import os

private let storeLog = Logger(subsystem: "com.newlix.notesapp", category: "store")

enum Message: Equatable {
    case noConnection
    case noConnectionScreen
    case wrongPassword
    case couldNotSetUp
    case couldNotChangePassword
    case couldNotLock
    case couldNotUnlock
    case noConnectionToLock
    /// Sync says the same sentence (SyncMessages.keyringUnusable).
    case keyringUnusable
    case changedElsewhere
    case lockedWithAnotherPassword
    case changeNotFinished
    case changedLeftNotes(updatedAt: [Int])
    /// Sync says the same sentence (SyncMessages.keychainUnreadable).
    case unlockKeychainUnreadable
    case unlockNoteUnreadable
    case unlockFirstDevicePrompt
    /// A Keychain that cannot be read says why the device has no key; the password is still the way on.
    case unlockPasswordPrompt
    case couldNotEdit
    case couldNotCreate
    case couldNotDelete
    case couldNotUndo
    case couldNotRead
    case cantOpenNotes
    case cantOpenNotesDetail
    case tryAgain

    var text: String {
        switch self {
        case .noConnection:
            return "Notes can't reach the server. Connect to your tailnet and try again."
        case .noConnectionScreen:
            return "Connect to your tailnet. Notes will keep trying."
        case .wrongPassword:
            return "That password is incorrect. Try again."
        case .couldNotSetUp:
            return "Notes couldn't set your password. Try again."
        case .couldNotChangePassword:
            return "Notes couldn't change the password. Try again."
        case .couldNotLock:
            return "Notes couldn't lock the note. Try again."
        case .couldNotUnlock:
            return "Notes couldn't unlock the note. Try again."
        case .noConnectionToLock:
            return "Notes can't reach the server to lock this note. Connect to your tailnet and try again."
        case .keyringUnusable:
            return "The server's password record is damaged. "
                + "Notes can't sync, lock, unlock or change a password until it is repaired."
        case .changedElsewhere:
            return "Your password was changed on another device. Enter that password to continue."
        case .lockedWithAnotherPassword:
            return "This note wasn't locked with your current password. Enter the password it was locked with."
        case .changeNotFinished:
            return "Notes changed the password on the server, but couldn't update the locked notes on this device. "
                + "They still open with your old password. Try again."
        case .changedLeftNotes(updatedAt: let times):
            return Self.changedLeftNotes(times)
        case .unlockKeychainUnreadable:
            return "Notes can't read its key in the Keychain. Unlock the device and try again."
        case .unlockNoteUnreadable:
            return "Notes can't read this note's lock. Update Notes on this device and try again."
        case .unlockFirstDevicePrompt:
            return "Enter the password you created on your other device."
        case .unlockPasswordPrompt:
            return "Enter your password."
        case .couldNotEdit:
            return "Notes couldn't save this change. Your next change saves the note."
        case .couldNotCreate:
            return "Notes couldn't create a note. Try again."
        case .couldNotDelete:
            return "Notes couldn't delete the note. Try again."
        case .couldNotUndo:
            return "Notes couldn't undo the delete. Try again."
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

    var refusesPassword: Bool {
        self == .wrongPassword || self == .changedElsewhere
    }

    var clearsTypedPassword: Bool {
        self == .wrongPassword
    }

    private static func changedLeftNotes(_ times: [Int]) -> String {
        let sorted = times.sorted()
        let listed = sorted.map { updatedAt($0) }
        if sorted.count == 1 {
            return "Notes changed the password. One locked note still has the password it was locked with: the one "
                + "updated \(listed[0]). To move it to the new password, open it with that password and copy its text "
                + "into a new note."
        }
        return "Notes changed the password. \(sorted.count) locked notes still have the password they were locked "
            + "with: the ones updated \(listed.joined(separator: ", ")). To move them to the new password, open each "
            + "with that password and copy its text into a new note."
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

enum SetupConflictRecovery: Equatable {
    case unlockWithTypedPassword(KeyringResponse)
    case recheckServer
}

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

struct OpenCopy: Equatable {
    var key: LockedNoteKey
    var text: String
    var blob: Data

    func isCurrent(with stored: Data?) -> Bool {
        stored == blob
    }
}

struct LockPress: Equatable {
    let noteID: String
    var working = false
    var failure: Message?
}

struct LockSheet: Identifiable, Equatable {
    let noteID: String
    var working = false
    var failure: Message?
    var id: String { noteID }
}

struct LockedDetail: Equatable {
    let noteID: String
    var justSealed: Bool
    var working = false
    var failure: Message?
    /// Kept through the failures after it: the session keeps its password here, and a typo alone would turn the
    /// detail to the state with no field.
    var asksForPassword = false
}

struct UndoOffer: Equatable {
    let note: Note
    let clearedSelection: Bool
}

/// A locked row a password change left on the password it was locked with, as the change saw it.
struct LeftNote: Equatable {
    let id: String
    let updatedAt: Int
}

private struct Unsaved: Equatable {
    let noteID: String
    let text: String
}

enum StoreFailure: Equatable {
    case underNote(Message)
    case inList(Message)
}

enum AttentionLine: Equatable {
    case sync(String, needsAction: Bool)
    case storeFailure(Message)
    case leftNotes(updatedAt: [Int])
    case undoOffer

    static func first(
        status: SyncStatus, listFailure: Message?, leftNotesUpdatedAt: [Int], undoOffered: Bool
    ) -> AttentionLine? {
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
        if !leftNotesUpdatedAt.isEmpty {
            return .leftNotes(updatedAt: leftNotesUpdatedAt)
        }
        return undoOffered ? .undoOffer : nil
    }

    var isError: Bool {
        switch self {
        case .sync(_, let needsAction):
            return needsAction
        case .storeFailure, .leftNotes:
            return true
        case .undoOffer:
            return false
        }
    }
}

private struct RewrappedNote: Sendable {
    let id: String
    let oldBlob: Data
    let newBlob: Data
    let key: LockedNoteKey?
}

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
            // lockPress stays: its in-flight seal still holds the button, and its line shows under its own note
            // alone.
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
    var showsPreview = false
    var lockSheet: LockSheet?
    private(set) var lockPress: LockPress?
    private(set) var unlockPrompt: Message = .unlockFirstDevicePrompt
    private(set) var lockedDetail: LockedDetail?
    private(set) var pendingAutofocusID: String?
    private var openCopies: [String: OpenCopy] = [:]
    /// Memory only, never the Keychain: a device that holds only the Keychain key stays locked out.
    ///
    /// Written through admitPassword and dropVerifiedPassword alone.
    private var verifiedPassword: String?

    var hasVerifiedPassword: Bool { verifiedPassword != nil }

    private(set) var isWorking = false
    private(set) var actionError: Message?
    private(set) var changeWorking = false
    private(set) var changeFailure: Message?
    private var pendingCommit: PendingChange?
    var hasPendingCommit: Bool { pendingCommit != nil }

    private(set) var undoOffer: UndoOffer?
    private var undoTimer: Task<Void, Never>?
    private var unsaved: Unsaved?
    private(set) var storeFailure: StoreFailure?
    private(set) var leftNotes: [LeftNote] = []

    var listStoreFailure: Message? {
        if case .inList(let message) = storeFailure { return message }
        return nil
    }

    var noteStoreFailure: Message? {
        if case .underNote(let message) = storeFailure { return message }
        return nil
    }

    private let store: LocalStore
    private let sync: Sync
    private var debouncedSync: Task<Void, Never>?
    private let api: NotesAPI
    private let keychain: MasterKeychain

    init(api: NotesAPI, storeDirectory: URL, keychain: MasterKeychain) throws {
        self.api = api
        self.keychain = keychain
        store = try Self.makeStore(at: storeDirectory)
        sync = Sync(store: store, api: api, masterKey: { try keychain.masterKey() })
    }

    private static func makeStore(at directory: URL) throws -> LocalStore {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try LocalStore(path: directory.appendingPathComponent("notes.sqlite"))
    }

    var selectedNote: Note? {
        notes.first { $0.id == selectedNoteID }
    }

    var visibleNotes: [Note] {
        guard !searchQuery.isEmpty else { return notes }
        return notes.filter { note in
            guard !note.isLocked, let text = note.text else { return false }
            return text.localizedCaseInsensitiveContains(searchQuery)
        }
    }

    var attentionLine: AttentionLine? {
        AttentionLine.first(
            status: status, listFailure: listStoreFailure, leftNotesUpdatedAt: leftNotesStillInList.map(\.updatedAt),
            undoOffered: undoOffer != nil)
    }

    /// Read off the list each time, never kept up by the delete, the undo and the pull that move a row.
    private var leftNotesStillInList: [LeftNote] {
        leftNotes.filter { left in
            notes.contains { $0.id == left.id && $0.isLocked && $0.updatedAt == left.updatedAt }
        }
    }

    private var canLockSelectedNote: Bool {
        guard let note = selectedNote else { return false }
        return !note.isLocked || isOpen(note.id)
    }

    var lockNoteEnabled: Bool {
        LockedDecisions.takesLockPress(
            canLock: canLockSelectedNote, pressInFlight: lockPress?.working == true, sheetUp: lockSheet != nil)
    }

    func start() async {
        #if os(macOS)
            // macOS 27.2, measured: a scene content swap before the window's first paint drops the window, so the
            // phase flip waits a second while the routing runs beside it.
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

    private func routeLaunch() async -> LockedDecisions.LaunchRoute? {
        guard case .checking = phase else { return nil }
        switch LockedDecisions.keychainRoute(keychain.read()) {
        case .ready:
            prepareReady()
            return .ready
        case .askServer(let prompt, let failure):
            return await LockedDecisions.keyringRoute(keyring: readKeyring(), prompt: prompt, failure: failure)
        }
    }

    private func readKeyring() async -> KeyringState? {
        do {
            return try await api.getKeyring()
        } catch {
            return nil
        }
    }

    private func keyringRoute() async -> LockedDecisions.LaunchRoute {
        await LockedDecisions.keyringRoute(keyring: readKeyring(), prompt: unlockPrompt)
    }

    /// The route was decided before the hold: a teardown in that second must not have the launch's decision land
    /// over it.
    private func enter(_ route: LockedDecisions.LaunchRoute) async {
        guard case .checking = phase else { return }
        await show(route)
    }

    private func show(_ route: LockedDecisions.LaunchRoute) async {
        switch route {
        case .ready:
            phase = .ready
            await syncNow()
        case .unlock(let prompt, let keyring, let failure):
            unlockPrompt = prompt
            actionError = failure
            phase = .unlock(keyring)
        case .setup:
            phase = .setup
        case .noConnection:
            phase = .noConnection
        }
    }

    /// The phase stays .noConnection while the check runs: a flip to .checking would flicker the spinner over the
    /// screen every 5 s while the tailnet is down.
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
                admitPassword(password)
                await enterReady()
            case .conflict:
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
            admitPassword(password)
            await enterReady()
        } catch {
            actionError = LockedDecisions.keyringFailure(error, failed: .wrongPassword)
        }
    }

    /// The session's verified password is never a source here: a form that replaces the password stands on what the
    /// person types now.
    @discardableResult
    func changePassword(current: String, new: String) async -> Bool {
        guard !changeWorking else { return false }
        changeWorking = true
        defer { changeWorking = false }
        changeFailure = nil
        if let pending = pendingCommit {
            return await commitAndSettle(pending)
        }
        let keyring: KeyringResponse
        do {
            guard case .present(let fetched) = try await api.getKeyring() else {
                syncAtOnce()
                return true
            }
            keyring = fetched
        } catch {
            changeFailure = LockedDecisions.keyringReadFailure(
                error, unreachable: .noConnection, failed: .couldNotChangePassword)
            return false
        }
        let updated: Data
        do {
            // One call unwraps and rewraps, so the master key never enters the app's memory.
            updated = try await runCrypto {
                try NotesCrypto.changePassword(keyring.blob, currentPassword: current, newPassword: new)
            }
        } catch {
            // Not through failing(): the refused password was typed, and a typo leaves the session's verified one
            // standing.
            changeFailure = LockedDecisions.keyringFailure(error, failed: .couldNotChangePassword)
            return false
        }
        let rewrapped: [RewrappedNote]
        do {
            rewrapped = try await rewrapLockedNotes(current: current, new: new)
        } catch {
            changeFailure = .couldNotChangePassword
            return false
        }
        let pending = PendingChange(current: current, new: new, notes: rewrapped)
        // The keyring goes first: with the local commit first, a sync in the window would push re-wrapped blobs no
        // keyring opens, lost on every other device.
        do {
            let outcome = try await api.putKeyring(baseVersion: keyring.version, blob: updated)
            switch outcome {
            case .applied:
                return await commitAndSettle(pending)
            case .conflict:
                changeFailure = failing(.changedElsewhere)
                return false
            }
        } catch {
            // A lost response may follow a PUT that landed: a keyring that opens under the new password took it.
            guard await keyringTook(new) else {
                changeFailure = LockedDecisions.keyringReadFailure(
                    error, unreachable: .noConnection, failed: .couldNotChangePassword)
                return false
            }
            return await commitAndSettle(pending)
        }
    }

    private func keyringTook(_ password: String) async -> Bool {
        do {
            guard case .present(let keyring) = try await api.getKeyring() else { return false }
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(keyring.blob, password: password) }
            return true
        } catch {
            return false
        }
    }

    /// Reads the store, since the list may miss a row a pull stored since it loaded, and rewraps in a task group:
    /// serial KDFs would hold the form about a second per note.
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

    /// A failed commit still admits the new password: the keyring that verifies it already holds it.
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
            if let key = note.key, var copy = openCopies[note.id] {
                copy.key = key
                copy.blob = note.newBlob
                openCopies[note.id] = copy
            }
        }
        admitPassword(pending.new)
        openSelectedDetail()
        reloadNotes()
        leftNotes = await settleLockedRows(written: written, pending: pending)
        reloadNotes()
        changeFailure = nil
        return true
    }

    private func settleLockedRows(written: [String], pending: PendingChange) async -> [LeftNote] {
        var left: [LeftNote] = []
        for row in notes where row.isLocked && !written.contains(row.id) {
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
                    left.append(LeftNote(id: row.id, updatedAt: row.updatedAt))
                } else if var copy = openCopies[row.id] {
                    copy.key = sealed.key
                    copy.blob = sealed.blob
                    openCopies[row.id] = copy
                }
            } catch {
                left.append(LeftNote(id: row.id, updatedAt: row.updatedAt))
            }
        }
        return left
    }

    /// No scheduleSync: creation is not a sync trigger, the first keystroke is.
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

    private func discardEmptyNotes() {
        for note in notes where note.text == "" {
            discardIfEmpty(note.id)
        }
    }

    func pressLock() {
        guard let note = selectedNote, lockNoteEnabled else { return }
        switch LockedDecisions.lockRoute(noteIsOpen: isOpen(note.id), verifiedPassword: verifiedPassword) {
        case .relock:
            // Nothing is written: every keystroke was already sealed into the store's blob.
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
                    lockPress = nil
                case .failed(let message):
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

    /// The keyring verifies the password first: a typo must not seal the note under a password nobody can recover.
    private func sealLockedNote(
        id: String, password: String, source: LockedDecisions.PasswordSource
    ) async -> SealOutcome {
        let keyring: KeyringResponse
        do {
            guard case .present(let fetched) = try await api.getKeyring() else {
                syncAtOnce()
                return .gone
            }
            keyring = fetched
        } catch {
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
            // A sync that found the device's key stale while the KDFs ran took the notes screen down: the password
            // verified is the old one, and nothing is sealed under it.
            guard case .ready = phase else { return .gone }
            let sealed = try store.sealPlainNote(id: id, now: nowMs()) { text in
                try NotesCrypto.sealLockedNote(text, id: id, key: key)
            }
            guard sealed else { return .gone }
        } catch {
            return .failed(.couldNotLock)
        }
        admitPassword(password)
        if selectedNoteID == id {
            lockedDetail = LockedDetail(noteID: id, justSealed: true)
        }
        reloadNotes()
        scheduleSync()
        return .sealed
    }

    func submitLockSheet(password: String) async {
        guard let noteID = lockSheet?.noteID, lockSheet?.working == false else { return }
        lockSheet?.working = true
        lockSheet?.failure = nil
        let outcome = await sealLockedNote(id: noteID, password: password, source: .typed)
        switch outcome {
        case .sealed, .gone:
            lockSheet = nil
        case .failed(let message):
            if lockSheet?.noteID == noteID {
                lockSheet?.working = false
                lockSheet?.failure = message
            }
        }
    }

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

    /// Written against the copy's blob, never the store's: a pull may have just written that one under another key.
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

    func editorText(for note: Note) -> String {
        if let copy = openCopies[note.id] {
            return copy.text
        }
        if let unsaved, unsaved.noteID == note.id {
            return unsaved.text
        }
        // Nil only in the one render between a copy closing and the detail turning to the locked state.
        return note.text ?? ""
    }

    func isOpen(_ id: String) -> Bool {
        openCopies[id] != nil
    }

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

    private func openSelectedDetail() {
        guard let id = selectedNoteID, let detail = lockedDetail, detail.noteID == id, !detail.working,
            verifiedPassword != nil
        else { return }
        Task { await openLockedNote(id: id) }
    }

    @discardableResult
    func openLockedNote(id: String, password: String) async -> OpenOutcome {
        await openSelected(id: id, password: password, source: .typed)
    }

    @discardableResult
    func openLockedNote(id: String) async -> OpenOutcome {
        guard let password = verifiedPassword else { return .gone }
        return await openSelected(id: id, password: password, source: .verified)
    }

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
                detail.asksForPassword = detail.asksForPassword || message == .lockedWithAnotherPassword
            }
            lockedDetail = detail
        }
        return outcome
    }

    private func open(id: String, password: String, source: LockedDecisions.PasswordSource) async -> OpenOutcome {
        let blob: Data
        do {
            guard let stored = try store.note(id: id), let storedBlob = stored.blob else { return .gone }
            blob = storedBlob
        } catch {
            // A failed read blames no password; the next attempt reads the row again.
            return .gone
        }
        do {
            let opened = try await runCrypto { try NotesCrypto.unlockLockedNote(blob, id: id, password: password) }
            openCopies[id] = OpenCopy(key: opened.key, text: opened.text, blob: blob)
            if lockedDetail?.noteID == id {
                lockedDetail = nil
            }
            // A second password that opens one note is not the account's.
            if source == .typed, verifiedPassword == nil {
                admitPassword(password)
            }
            return .opened
        } catch {
            return .failed(await failureOfOpen(error, password: password, source: source))
        }
    }

    /// The session's password is no typo, so a blob's refusal is the note's or the account's: the keyring says which.
    private func failureOfOpen(
        _ error: any Error, password: String, source: LockedDecisions.PasswordSource
    ) async -> Message {
        guard source == .verified, error as? NotesCrypto.Error != .unsupportedBlobFormat else {
            return LockedDecisions.blobFailure(error)
        }
        return failing(LockedDecisions.verifiedOpenFailure(keyring: await checkKeyring(under: password)))
    }

    private func checkKeyring(under password: String) async -> LockedDecisions.KeyringCheck {
        let keyring: KeyringResponse
        do {
            guard case .present(let fetched) = try await api.getKeyring() else {
                return .unknown
            }
            keyring = fetched
        } catch {
            return LockedDecisions.keyringCheck(readFailed: error)
        }
        do {
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(keyring.blob, password: password) }
            return .opens
        } catch {
            return LockedDecisions.keyringCheck(unwrapFailed: error)
        }
    }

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

    nonisolated static func selectionAfterDelete(
        deletedID: String, in visible: [String], selectedID: String?
    ) -> String? {
        guard selectedID == deletedID else { return nil }
        let remaining = visible.filter { $0 != deletedID }
        guard !remaining.isEmpty else { return nil }
        let index = visible.firstIndex { $0 == deletedID } ?? 0
        return remaining[min(index, remaining.count - 1)]
    }

    private func offerUndo(with offer: UndoOffer) {
        undoOffer = offer
        undoTimer?.cancel()
        undoTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.undoOffer = nil
        }
    }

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

    func appBecameActive() {
        switch phase {
        case .ready:
            syncAtOnce()
        case .noConnection:
            Task { await retryConnection() }
        case .checking, .setup, .unlock:
            break
        }
    }

    func syncNow() async {
        // On the unlock and setup screens a sync reads "no key here" as a stale key and turns the screen's prompt
        // into the stale-key one.
        guard case .ready = phase else { return }
        await handleSyncStatus(sync.syncNow())
    }

    private func syncAtOnce() {
        Task { await syncNow() }
    }

    private func scheduleSync() {
        debouncedSync?.cancel()
        debouncedSync = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    private func handleSyncStatus(_ newStatus: SyncStatus) async {
        status = newStatus
        guard case .needsUnlock = newStatus else {
            reconcileOpenCopies()
            reloadNotes()
            showDetail()
            return
        }
        await resetForStaleKey()
    }

    private func resetForStaleKey() async {
        unlockPrompt = .changedElsewhere
        dropVerifiedPassword()
        keychain.delete()
        openCopies = [:]
        pendingCommit = nil
        // A sheet left up at the teardown would re-present on the next notes screen.
        lockSheet = nil
        undoOffer = nil
        undoTimer?.cancel()
        notes = []
        selectedNoteID = nil
        await show(keyringRoute())
    }

    /// A copy whose blob a sync replaced would seal edits under a key the new wrap does not hold: no password would
    /// open the note.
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

    private func prepareReady() {
        reloadNotes()
        discardEmptyNotes()
        #if os(macOS)
            // macOS alone: on iPhone a launch selection pushes the editor and costs a Back press.
            if selectedNoteID == nil {
                selectedNoteID = notes.first?.id
            }
        #endif
    }

    private func failing(_ message: Message) -> Message {
        if message.refusesPassword {
            dropVerifiedPassword()
        }
        return message
    }

    private func admitPassword(_ password: String) {
        verifiedPassword = password
    }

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
