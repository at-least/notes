import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import Observation
import os

private let storeLog = Logger(subsystem: "com.newlix.notesapp", category: "store")
private let sessionLog = Logger(subsystem: "com.newlix.notesapp", category: "session")

/// The failure a catch turns into a sentence or a silent end.
private func logFailure(_ error: any Error, in function: String = #function) {
    sessionLog.error("\(function, privacy: .public) failed: \(String(describing: error), privacy: .public)")
}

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
    case unlockPasswordPrompt
    case couldNotEdit
    case couldNotCreate
    case couldNotDelete
    case couldNotUndo
    case couldNotRead
    case cantOpenNotes
    case cantOpenNotesDetail
    case tryAgain
    case lockedNote
    case changePasswordNeedsSetup
    case changePasswordNeedsUnlock
    case changePasswordNeedsConnection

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
                + "They still open with your old password. Notes will keep trying."
        case .changedLeftNotes(updatedAt: let times):
            return Self.changedLeftNotes(times)
        case .unlockKeychainUnreadable:
            return "Notes can't read its key in the Keychain. Unlock the device. Notes will try again."
        case .unlockNoteUnreadable:
            return "This note was locked by a newer version of Notes. Update Notes on this device to open it."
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
        case .lockedNote:
            return "Locked Note"
        case .changePasswordNeedsSetup:
            return "Notes has no password yet. Create one in the Notes window."
        case .changePasswordNeedsUnlock:
            return "Unlock Notes in its window to change the password."
        case .changePasswordNeedsConnection:
            return "Notes can't reach the server. Connect to your tailnet to change the password."
        }
    }

    var clearsTypedPassword: Bool {
        self == .wrongPassword || self == .lockedWithAnotherPassword
    }

    private static func changedLeftNotes(_ times: [Int]) -> String {
        let sorted = times.sorted()
        let listed = sorted.map { Note.relativeDate(of: $0, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent) }
        if sorted.count == 1 {
            return "Notes changed the password. One locked note still has the password it was locked with: the one "
                + "last edited \(listed[0]). To move it to the new password, open it with that password."
        }
        return "Notes changed the password. \(sorted.count) locked notes still have the password they were locked "
            + "with: the ones last edited \(listed.joined(separator: ", ")). To move them to the new password, open "
            + "each with that password."
    }
}

enum Phase {
    case checking
    case noConnection
    case setup
    case unlock(KeyringResponse)
    case ready
}

/// A New Note press's ask that the editor of its note take the focus; each press is a new number, so an editor
/// already showing that note tells a press from the one before it.
struct FocusRequest: Equatable {
    let noteID: String
    let number: UInt
}

enum OpenOutcome: Equatable {
    case opened
    case gone
    case failed(Message)
}

private enum OpenStart {
    case deriving(Data)
    case ended(OpenOutcome)
}

/// What an open's derivation found: an end, or a note open under a typed password other than the session's, which
/// the open then moves to the session's.
private enum BlobOpen {
    case ended(OpenEnd)
    case underAnotherPassword(OpenCopy, sessionPassword: String)
}

struct OpenCopy: Equatable {
    var key: LockedNoteKey
    var text: String
    var blob: Data

    func isCurrent(with stored: Data?) -> Bool {
        stored == blob
    }
}

enum Seal: Equatable {
    case pressing(noteID: String)
    case refused(noteID: String, failure: Message)
    case sheet(noteID: String, isWorking: Bool = false, failure: Message? = nil)
}

struct LockPress: Equatable {
    let noteID: String
    var isWorking = false
    var failure: Message?
}

struct LockSheet: Identifiable, Equatable {
    let noteID: String
    var isWorking = false
    var failure: Message?
    var id: String { noteID }
}

struct LockedState: Equatable {
    let noteID: String
    var failure: Message?
    var asksForPassword = false
    var isRelocked = false
}

struct LockedDetail: Equatable {
    let noteID: String
    var isJustSealed: Bool
    var isWorking = false
    var failure: Message?
    var asksForPassword = false
}

struct UndoOffer: Equatable {
    let note: Note
    let clearedSelection: Bool
}

struct LeftNote: Equatable {
    let id: String
    let updatedAt: Int
}

private struct Unsaved: Equatable {
    let noteID: String
    let text: String
}

private enum EditWrite {
    case written
    case rowMoved
}

enum StoreRefusal: Equatable {
    case edit
    case create
    case delete
    case undo
    case read

    var message: Message {
        switch self {
        case .edit:
            return .couldNotEdit
        case .create:
            return .couldNotCreate
        case .delete:
            return .couldNotDelete
        case .undo:
            return .couldNotUndo
        case .read:
            return .couldNotRead
        }
    }

    func standsUnderNote(selectedID: String?) -> Bool {
        self == .edit || (self == .read && selectedID != nil)
    }
}

enum AttentionLine: Equatable {
    case sync(String, needsAction: Bool)
    case storeFailure(Message)
    case changeNotFinished
    case leftNotes(updatedAt: [Int])
    case undoOffer

    /// The first line that stands, in this order, or nil when none does.
    init?(
        status: SyncStatus, listFailure: Message?, changeNotFinished: Bool, leftNotesUpdatedAt: [Int], isUndoOffered: Bool
    ) {
        switch status {
        case .failed(let message):
            self = .sync(message, needsAction: true)
            return
        case .retrying(let message):
            self = .sync(message, needsAction: false)
            return
        case .idle, .needsUnlock:
            break
        }
        if let listFailure {
            self = .storeFailure(listFailure)
        } else if changeNotFinished {
            self = .changeNotFinished
        } else if !leftNotesUpdatedAt.isEmpty {
            self = .leftNotes(updatedAt: leftNotesUpdatedAt)
        } else if isUndoOffered {
            self = .undoOffer
        } else {
            return nil
        }
    }

    var isError: Bool {
        switch self {
        case .sync(_, let needsAction):
            return needsAction
        case .storeFailure, .leftNotes:
            return true
        case .changeNotFinished, .undoOffer:
            return false
        }
    }
}

struct RewrappedNote: Equatable, Sendable {
    let id: String
    let oldBlob: Data
    let newBlob: Data
    let key: LockedNoteKey?
}

struct KeptCommit: Equatable, Sendable {
    let current: String
    let new: String
    let notes: [RewrappedNote]
}

/// How a password change ended.
///
/// A commit the store refused still finishes the change: the keyring holds the new password, and the kept commit
/// lands at a later sync with nothing for the form to do.
enum ChangeEnd: Equatable {
    case finished
    case noRecord
    case failed(Message)
    case beaten

    var closesForm: Bool {
        switch self {
        case .finished, .noRecord:
            return true
        case .failed, .beaten:
            return false
        }
    }
}

enum Change: Equatable {
    case running
    case failed(Message)

    var failure: Message? {
        guard case .failed(let message) = self else { return nil }
        return message
    }

    func ending(_ end: ChangeEnd) -> Change? {
        guard case .running = self else { return nil }
        switch end {
        case .finished, .noRecord:
            return nil
        case .failed(let message):
            return .failed(message)
        case .beaten:
            return .failed(.changedElsewhere)
        }
    }

    func heard(formShown: Bool) -> Change? {
        if case .failed = self, !formShown {
            return nil
        }
        return self
    }
}

enum SealEnd: Equatable {
    case sealed
    case gone
    case noRecord
    case refused
    case unreachable
    case damaged
    case failed
}

enum SealLanding: Equatable {
    case ends
    case sheet(failure: Message)
    case press(failure: Message)
}

enum OpenEnd: Equatable {
    case opened
    case moved
    case gone
    case unreadable
    case rowUnreadable
    case wrongPassword
    /// The note refused a password the keyring holds: it was locked with another.
    case refused
    /// The note refused a typed password and the keyring could not say whether it is the account's.
    case unconfirmed(Message)

    var sentence: Message? {
        switch self {
        case .opened, .gone:
            return nil
        case .unreadable:
            return .unlockNoteUnreadable
        case .rowUnreadable, .moved:
            return .couldNotUnlock
        case .wrongPassword:
            return .wrongPassword
        case .refused:
            return .lockedWithAnotherPassword
        case .unconfirmed(let sentence):
            return sentence
        }
    }

    var asksForAnotherPassword: Bool {
        self == .refused
    }
}

private struct Session {
    let number: UInt
    /// Memory only, never the Keychain: a device that holds only the Keychain key stays locked out.
    var password: String?
    var openCopies: [String: OpenCopy] = [:]
    var sealedHere: [String: Data] = [:]
    var opening: Set<String> = []
    var seal: Seal?
    var locked: LockedState?
    var change: Change?
    var keptCommit: KeptCommit?
    var undoOffer: UndoOffer?
    var unsaved: Unsaved?
    var storeRefusal: StoreRefusal?
    var status: SyncStatus = .idle
}

/// The two platforms select differently: macOS keeps a selection, iPhone leaves the list bare, since a selection
/// covers it with the editor.
enum Idiom {
    case mac
    case phone

    static var current: Idiom {
        #if os(macOS)
            return .mac
        #else
            return .phone
        #endif
    }
}

@MainActor
@Observable
final class AppModel {
    private(set) var phase: Phase = .checking
    private(set) var notes: [Note] = []
    var selectedNoteID: String? {
        didSet {
            if selectedNoteID != oldValue {
                selectionChanged(from: oldValue)
            }
        }
    }
    var searchQuery = ""
    var showsPreview = false
    private(set) var unlockPrompt: Message = .unlockFirstDevicePrompt
    private(set) var focusRequest: FocusRequest?
    private var focusRequestsMade: UInt = 0
    private var session: Session?
    private(set) var isWorking = false
    private(set) var actionError: Message?
    private(set) var leftNotes: [LeftNote] = []
    private(set) var isChangePasswordFormShown = false

    var lockPress: LockPress? {
        switch session?.seal {
        case .pressing(let noteID):
            return LockPress(noteID: noteID, isWorking: true)
        case .refused(let noteID, let failure):
            return LockPress(noteID: noteID, failure: failure)
        case .sheet, nil:
            return nil
        }
    }

    var lockSheet: LockSheet? {
        switch session?.seal {
        case .sheet(let noteID, let isWorking, let failure):
            return LockSheet(noteID: noteID, isWorking: isWorking, failure: failure)
        case .pressing, .refused, nil:
            return nil
        }
    }

    var lockedDetail: LockedDetail? {
        guard let state = session?.locked else { return nil }
        return LockedDetail(
            noteID: state.noteID,
            isJustSealed: state.isRelocked || isSealedHere(state.noteID),
            isWorking: session?.opening.contains(state.noteID) ?? false,
            failure: state.failure,
            asksForPassword: state.asksForPassword)
    }

    var hasVerifiedPassword: Bool {
        session?.password != nil
    }

    var isChangeRunning: Bool {
        if case .running = session?.change {
            return true
        }
        return false
    }

    var changeFailure: Message? {
        session?.change?.failure
    }

    var hasPendingCommit: Bool {
        session?.keptCommit != nil
    }

    var undoOffer: UndoOffer? {
        session?.undoOffer
    }

    var storeFailure: StoreRefusal? {
        session?.storeRefusal
    }

    var status: SyncStatus {
        session?.status ?? .idle
    }

    var noteStoreFailure: Message? {
        guard let refusal = session?.storeRefusal, refusal.standsUnderNote(selectedID: selectedNoteID) else {
            return nil
        }
        return refusal.message
    }

    private let store: LocalStore
    private let sync: Sync
    private let api: NotesAPI
    private let keychain: MasterKeychain
    private let idiom: Idiom
    private var sessionsMade: UInt = 0
    private var undoTimer: Task<Void, Never>?
    private var debouncedSync: Task<Void, Never>?

    init(api: NotesAPI, store: LocalStore, keychain: MasterKeychain, idiom: Idiom = Idiom.current) {
        self.api = api
        self.keychain = keychain
        self.idiom = idiom
        self.store = store
        // Autoupdating: a zone or a language changed while the app runs reaches the next sync.
        sync = Sync(
            store: store, api: api, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
            masterKey: { () throws(KeychainReadFailure) -> SymmetricKey? in try keychain.masterKey() })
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
        let underNote = session?.storeRefusal?.standsUnderNote(selectedID: selectedNoteID) ?? false
        return AttentionLine(
            status: status,
            listFailure: underNote ? nil : session?.storeRefusal?.message,
            changeNotFinished: hasPendingCommit,
            leftNotesUpdatedAt: leftNotesStillInList.map(\.updatedAt),
            isUndoOffered: undoOffer != nil)
    }

    private var leftNotesStillInList: [LeftNote] {
        leftNotes.filter { left in
            notes.contains { $0.id == left.id && $0.isLocked && $0.updatedAt == left.updatedAt }
        }
    }

    private var canLockSelectedNote: Bool {
        guard let note = selectedNote else { return false }
        return !note.isLocked || isOpen(note.id)
    }

    private func isSealedHere(_ id: String) -> Bool {
        guard let sealed = session?.sealedHere[id] else { return false }
        return notes.contains { $0.id == id && $0.isLocked && $0.blob == sealed }
    }

    var isLockNoteEnabled: Bool {
        Decisions.takesLockPress(canLock: canLockSelectedNote, seal: session?.seal)
    }

    /// A run's result counts only while the session it began in stands: every awaited step shows this before it
    /// writes.
    private func holds(_ number: UInt) -> Bool {
        session?.number == number
    }

    func start() async {
        #if os(macOS)
            // macOS 27.2, measured 2026-12-01: a scene content swap before the window's first paint drops the window, so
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

    private func routeLaunch() async -> Decisions.LaunchRoute? {
        guard case .checking = phase else { return nil }
        switch Decisions.keychainRoute(keychain.read()) {
        case .ready:
            beginSession(password: nil)
            return .ready
        case .askServer(let prompt, let failure):
            let record = await readRecord()
            return Decisions.keyringRoute(record, prompt: prompt, failure: failure)
        }
    }

    private func keyringRoute() async -> Decisions.LaunchRoute {
        let record = await readRecord()
        return Decisions.keyringRoute(record, prompt: unlockPrompt)
    }

    /// The route was decided before the hold: a teardown in that second must not have the launch's decision land
    /// over it.
    private func enter(_ route: Decisions.LaunchRoute) async {
        guard case .checking = phase else { return }
        await show(route)
    }

    private func show(_ route: Decisions.LaunchRoute) async {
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
                let masterKey = NotesCrypto.makeMasterKey()
                let blob = try NotesCrypto.makeKeyring(masterKey: masterKey, password: password)
                return (masterKey, blob)
            }
            let outcome = try await api.putKeyring(baseVersion: 0, blob: keyring)
            switch outcome {
            case .applied:
                keychain.save(key)
                await enterReady(password: password)
            case .conflict:
                let record = await readRecord()
                switch Decisions.setupConflictRecovery(after: record) {
                case .unlockWithTypedPassword(let existing):
                    await show(.unlock(prompt: unlockPrompt, keyring: existing))
                    await unlock(with: password)
                case .recheckServer:
                    await show(keyringRoute())
                }
            }
        } catch {
            logFailure(error)
            actionError = Decisions.serverOutOfReach(after: error) ? .noConnection : .couldNotSetUp
        }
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
            await enterReady(password: password)
        } catch {
            logFailure(error)
            actionError = Decisions.keyringFailure(error, failed: .wrongPassword)
        }
    }

    private func enterReady(password: String) async {
        beginSession(password: password)
        await show(.ready)
    }

    private func beginSession(password: String?) {
        sessionsMade += 1
        session = Session(number: sessionsMade, password: password)
        reloadNotes()
        discardEmptyNotes()
        if idiom == .mac, selectedNoteID == nil {
            selectedNoteID = notes.first?.id
        }
    }

    private func readRecord() async -> RecordAnswer {
        do {
            switch try await api.keyring() {
            case .present(let keyring):
                return .present(keyring)
            case .absent:
                return .missing(.none)
            }
        } catch {
            logFailure(error)
            return Decisions.recordAnswer(readFailed: error)
        }
    }

    private func checkRecord(under password: String) async -> Decisions.KeyringCheck {
        let record = await readRecord()
        guard case .present(let keyring) = record else {
            return record == .missing(.unreachable) ? .unreachable : .unknown
        }
        do {
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(keyring.blob, password: password) }
            return .opens
        } catch {
            logFailure(error)
            return Decisions.keyringCheck(unwrapFailed: error)
        }
    }

    /// Changes the password, true when the change ended in a way that closes the form.
    ///
    /// A kept commit lands first: its locked notes still open under the password before it, which this change's
    /// current password no longer opens.
    @discardableResult
    func changePassword(current: String, new: String) async -> Bool {
        guard let number = session?.number, !isChangeRunning else { return false }
        session?.change = .running
        await landKeptCommit()
        guard holds(number) else { return false }
        if hasPendingCommit {
            return landChange(.failed(.changeNotFinished), in: number)
        }
        return await runChange(current: current, new: new, in: number)
    }

    /// The kept commit is a store write alone, no derivation and no network, so each sync trigger retries it.
    private func landKeptCommit() async {
        guard let number = session?.number, let kept = session?.keptCommit else { return }
        session?.keptCommit = nil
        _ = await commit(kept, in: number)
    }

    private func runChange(current: String, new: String, in number: UInt) async -> Bool {
        let keyring: KeyringResponse
        switch await readRecord() {
        case .present(let fetched):
            keyring = fetched
        case .missing(let answer):
            return landChange(Decisions.changeEnd(answer), in: number)
        }
        let updated: Data
        do {
            // One call unwraps and rewraps, so the master key never enters the app's memory.
            updated = try await runCrypto {
                try NotesCrypto.changePassword(ofKeyring: keyring.blob, currentPassword: current, newPassword: new)
            }
        } catch {
            logFailure(error)
            return landChange(.failed(Decisions.keyringFailure(error, failed: .couldNotChangePassword)), in: number)
        }
        guard holds(number) else { return false }
        let rewrapped: [RewrappedNote]
        do {
            rewrapped = try await rewrapLockedNotes(current: current, new: new)
        } catch {
            logFailure(error)
            return landChange(.failed(.couldNotChangePassword), in: number)
        }
        guard holds(number) else { return false }
        let kept = KeptCommit(current: current, new: new, notes: rewrapped)
        let put: PutKeyringOutcome
        do {
            put = try await api.putKeyring(baseVersion: keyring.version, blob: updated)
        } catch {
            logFailure(error)
            let check = await checkRecord(under: new)
            guard holds(number) else { return false }
            if let message = Decisions.lostPutFailure(putError: error, keyring: check) {
                return landChange(.failed(message), in: number)
            }
            return await commitAndFinish(kept, in: number)
        }
        guard holds(number) else { return false }
        switch put {
        case .applied:
            return await commitAndFinish(kept, in: number)
        case .conflict:
            return landChange(.beaten, in: number)
        }
    }

    /// The new password stands once the keyring took it, though the commit be refused: a kept commit that lands later
    /// leaves the session's password as checks since then left it.
    private func commitAndFinish(_ kept: KeptCommit, in number: UInt) async -> Bool {
        session?.password = kept.new
        guard await commit(kept, in: number) else { return false }
        return landChange(.finished, in: number)
    }

    private func landChange(_ end: ChangeEnd, in number: UInt) -> Bool {
        guard holds(number) else { return false }
        if end == .beaten {
            session?.password = nil
        }
        let heard = (session?.change?.ending(end))?.heard(formShown: isChangePasswordFormShown)
        session?.change = heard
        if case .noRecord = end {
            syncAtOnce()
        }
        return end.closesForm
    }

    func changePasswordFormOpened() {
        isChangePasswordFormShown = true
    }

    func changePasswordFormClosed() {
        isChangePasswordFormShown = false
        let heard = session?.change?.heard(formShown: false)
        session?.change = heard
    }

    /// Rewraps in a task group: one note after another would hold the form for every note's derivations.
    private func rewrapLockedNotes(current: String, new: String) async throws -> [RewrappedNote] {
        let copies = session?.openCopies ?? [:]
        let locked = try store.notes().filter(\.isLocked)
        return try await withThrowingTaskGroup(of: RewrappedNote?.self) { group in
            for row in locked {
                guard let oldBlob = row.blob else {
                    preconditionFailure("a living locked row holds its blob (the store's CHECK); \(row.id) has none")
                }
                // Only a copy current with the row: one a pull moved under (or an edit moved on) would seal its text over
                // another device's blob.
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
                        // The settle takes the row after the commit.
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

    /// False only when the session ended before the commit and its settle did.
    private func commit(_ kept: KeptCommit, in number: UInt) async -> Bool {
        guard holds(number) else { return false }
        let written: [String]
        do {
            written = try store.rewrapLockedBlobs(
                kept.notes.map { BlobChange(id: $0.id, expected: $0.oldBlob, blob: $0.newBlob) })
        } catch {
            storeLog.error("commit's rewrapped blobs were refused: \(String(describing: error), privacy: .public)")
            session?.keptCommit = kept
            return true
        }
        for note in kept.notes where written.contains(note.id) {
            adopt(note.newBlob, key: note.key, of: note.id)
        }
        session?.locked = nil
        reloadNotes()
        let left = await settle(notes.filter(\.isLocked), written: written, kept: kept, in: number)
        guard let left else { return false }
        leftNotes = left
        reloadNotes()
        return true
    }

    private func adopt(_ blob: Data, key: LockedNoteKey?, of id: String) {
        if let key, var copy = session?.openCopies[id] {
            copy.key = key
            copy.blob = blob
            session?.openCopies[id] = copy
        }
        sealedHereFollows(blob, of: id)
    }

    /// The seal this session put on a row is known by the row's blob: a blob this device writes for it takes over.
    private func sealedHereFollows(_ blob: Data, of id: String) {
        if session?.sealedHere[id] != nil {
            session?.sealedHere[id] = blob
        }
    }

    private func settle(_ rows: [Note], written: [String], kept: KeptCommit, in number: UInt) async -> [LeftNote]? {
        var left: [LeftNote] = []
        for row in rows where !written.contains(row.id) {
            guard let blob = row.blob else {
                preconditionFailure("a living locked row holds its blob (the store's CHECK); \(row.id) has none")
            }
            do {
                let text = try await runCrypto {
                    try NotesCrypto.unlockLockedNote(blob, id: row.id, password: kept.current).text
                }
                guard holds(number) else { return nil }
                let sealed = try await runCrypto {
                    try NotesCrypto.makeLockedNote(text, id: row.id, password: kept.new)
                }
                guard holds(number) else { return nil }
                guard try store.rewrapLockedBlobs([BlobChange(id: row.id, expected: blob, blob: sealed.blob)]) == [row.id]
                else {
                    left.append(LeftNote(id: row.id, updatedAt: row.updatedAt))
                    continue
                }
                adopt(sealed.blob, key: sealed.key, of: row.id)
            } catch {
                let failure = "a change left the locked note \(row.id) on the password it was locked with: \(error)"
                storeLog.error("\(failure, privacy: .public)")
                left.append(LeftNote(id: row.id, updatedAt: row.updatedAt))
            }
        }
        return left
    }

    /// A note is written only inside a session: one written before it begins is discarded by the session's start,
    /// leaving a selection that names no row.
    var isNewNoteEnabled: Bool {
        session != nil
    }

    func openNewNote() {
        guard isNewNoteEnabled else { return }
        searchQuery = ""
        showsPreview = false
        if let open = selectedNote, open.text == "" {
            requestFocus(of: open.id)
            return
        }
        let id = UUID().uuidString.lowercased()
        do {
            try store.createNote(id: id, text: "", now: nowMs())
        } catch {
            recordRefusal(.create, error)
            return
        }
        endRefusal(of: .create)
        reloadNotes()
        selectedNoteID = id
        requestFocus(of: id)
    }

    private func requestFocus(of id: String) {
        focusRequestsMade += 1
        focusRequest = FocusRequest(noteID: id, number: focusRequestsMade)
    }

    private func recordRefusal(_ attempt: StoreRefusal, _ error: any Error) {
        storeLog.error(
            "the store refused the \(String(describing: attempt), privacy: .public): \(String(describing: error), privacy: .public)"
        )
        session?.storeRefusal = attempt
    }

    private func endRefusal(of attempt: StoreRefusal) {
        if session?.storeRefusal == attempt {
            session?.storeRefusal = nil
        }
    }

    private func discardIfEmpty(_ id: String) {
        do {
            if try store.discardEmptyNote(id: id, now: nowMs()) {
                reloadNotes()
                scheduleSync()
            }
        } catch {
            recordRefusal(.delete, error)
        }
    }

    private func discardEmptyNotes() {
        for note in notes where note.text == "" {
            discardIfEmpty(note.id)
        }
    }

    private func selectionChanged(from left: String?) {
        focusRequest = nil
        showsPreview = false
        if let left, session?.unsaved?.noteID == left {
            session?.unsaved = nil
            endRefusal(of: .edit)
        }
        session?.locked = nil
        if case .refused(let refused, _) = session?.seal, refused == left {
            session?.seal = nil
        }
        if let left {
            discardIfEmpty(left)
        }
        setUpDetail()
    }

    func pressLock() {
        guard let note = selectedNote, isLockNoteEnabled, var standing = session else { return }
        switch Decisions.lockRoute(noteIsOpen: isOpen(note.id), verifiedPassword: standing.password) {
        case .relock:
            standing.openCopies[note.id] = nil
            standing.locked = LockedState(noteID: note.id, isRelocked: true)
            session = standing
        case .sheet:
            standing.seal = .sheet(noteID: note.id)
            session = standing
        case .sealWithVerified(let password):
            standing.seal = .pressing(noteID: note.id)
            session = standing
            let number = standing.number
            Task {
                await runSeal(of: note.id, with: .session(password), in: number)
            }
        }
    }

    func lockSheetDismissed() {
        if case .sheet(_, false, _) = session?.seal {
            session?.seal = nil
        }
    }

    func submitLockSheet(password: String) async {
        guard let number = session?.number, case .sheet(let noteID, false, _) = session?.seal else { return }
        session?.seal = .sheet(noteID: noteID, isWorking: true)
        await runSeal(of: noteID, with: .typed(password), in: number)
    }

    private func runSeal(of id: String, with password: KeyPassword, in number: UInt) async {
        let keyring: KeyringResponse
        switch await readRecord() {
        case .present(let fetched):
            keyring = fetched
        case .missing(let answer):
            return landSeal(Decisions.sealEnd(answer), of: id, with: password, in: number)
        }
        do {
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(keyring.blob, password: password.text) }
        } catch {
            logFailure(error)
            return landSeal(Decisions.sealEnd(verificationFailed: error), of: id, with: password, in: number)
        }
        do {
            let key = try await runCrypto { try NotesCrypto.makeLockedNoteKey(id: id, password: password.text) }
            guard holds(number) else { return }
            let sealed = try store.sealPlainNote(id: id, now: nowMs()) { text in
                try NotesCrypto.sealLockedNote(text, key: key)
            }
            landSeal(sealed ? .sealed : .gone, of: id, with: password, in: number)
        } catch {
            logFailure(error)
            landSeal(.failed, of: id, with: password, in: number)
        }
    }

    private func landSeal(_ end: SealEnd, of id: String, with password: KeyPassword, in number: UInt) {
        guard holds(number) else { return }
        if Decisions.dropsSessionPassword(password, recordRefused: end == .refused) {
            session?.password = nil
        }
        if case .sealed = end {
            session?.password = password.text
            do {
                session?.sealedHere[id] = try store.note(id: id)?.blob
            } catch {
                storeLog.error("the sealed row was not read back: \(String(describing: error), privacy: .public)")
                session?.sealedHere[id] = nil
            }
            reloadNotes()
            scheduleSync()
        }
        if case .noRecord = end {
            syncAtOnce()
        }
        switch Decisions.sealLanding(end, of: id, password: password, selectedID: selectedNoteID) {
        case .ends:
            session?.seal = nil
        case .sheet(let failure):
            session?.seal = .sheet(noteID: id, failure: failure)
        case .press(let failure):
            session?.seal = .refused(noteID: id, failure: failure)
        }
    }

    func saveEdit(id: String, to text: String) {
        let ended: EditWrite
        do {
            ended = try write(id: id, to: text)
        } catch {
            recordRefusal(.edit, error)
            session?.unsaved = Unsaved(noteID: id, text: text)
            return
        }
        guard ended == .written else { return }
        session?.unsaved = nil
        endRefusal(of: .edit)
        reloadNotes()
        scheduleSync()
    }

    private func write(id: String, to text: String) throws -> EditWrite {
        if let copy = session?.openCopies[id] {
            let blob = try NotesCrypto.sealLockedNote(text, key: copy.key)
            guard
                try store.replaceLockedBlobs(
                    [BlobChange(id: id, expected: copy.blob, blob: blob)], now: nowMs()
                ) == [id]
            else {
                session?.openCopies[id] = nil
                reloadNotes()
                return .rowMoved
            }
            session?.openCopies[id] = OpenCopy(key: copy.key, text: text, blob: blob)
            sealedHereFollows(blob, of: id)
            return .written
        }
        guard try store.note(id: id) != nil, try store.setText(id: id, text: text, now: nowMs()) else {
            reloadNotes()
            return .rowMoved
        }
        return .written
    }

    func editorText(for note: Note) -> String {
        if let unsaved = session?.unsaved, unsaved.noteID == note.id {
            return unsaved.text
        }
        if let copy = session?.openCopies[note.id] {
            return copy.text
        }
        // Nil only in the one render between a copy closing and the detail turning to the locked state.
        return note.text ?? ""
    }

    func isOpen(_ id: String) -> Bool {
        session?.openCopies[id] != nil
    }

    private func setUpDetail() {
        let lockedNoteID = selectedNote.flatMap { $0.isLocked ? $0.id : nil }
        let setup = Decisions.detailSetup(
            lockedNoteID: lockedNoteID,
            hasCopy: lockedNoteID.map { isOpen($0) } ?? false,
            standing: session?.locked,
            isSealedHere: lockedNoteID.map { isSealedHere($0) } ?? false,
            hasPassword: hasVerifiedPassword,
            isOpening: lockedNoteID.map { session?.opening.contains($0) ?? false } ?? false)
        session?.locked = setup.state
        guard setup.startsOpen, let id = lockedNoteID, let password = session?.password, let number = session?.number,
            case .deriving(let blob) = beginOpen(id, with: .session(password), in: number)
        else {
            return
        }
        Task {
            await finishOpen(id, from: blob, with: .session(password), in: number)
        }
    }

    @discardableResult
    func openLockedNote(id: String, password: String) async -> OpenOutcome {
        guard let number = session?.number else { return .gone }
        return await runOpen(id, with: .typed(password), in: number)
    }

    @discardableResult
    func openLockedNote(id: String) async -> OpenOutcome {
        guard let number = session?.number, let password = session?.password else { return .gone }
        return await runOpen(id, with: .session(password), in: number)
    }

    private func runOpen(_ id: String, with password: KeyPassword, in number: UInt) async -> OpenOutcome {
        switch beginOpen(id, with: password, in: number) {
        case .deriving(let blob):
            return await finishOpen(id, from: blob, with: password, in: number)
        case .ended(let outcome):
            return outcome
        }
    }

    private func beginOpen(_ id: String, with password: KeyPassword, in number: UInt) -> OpenStart {
        guard holds(number), session?.locked?.noteID == id, session?.opening.contains(id) == false else {
            return .ended(.gone)
        }
        session?.opening.insert(id)
        session?.locked?.failure = nil
        do {
            if let blob = try lockedBlob(of: id) {
                return .deriving(blob)
            }
            return .ended(landOpen(.gone, of: id))
        } catch {
            logFailure(error)
            return .ended(landOpen(.rowUnreadable, of: id))
        }
    }

    private func finishOpen(_ id: String, from blob: Data, with password: KeyPassword, in number: UInt) async -> OpenOutcome {
        guard let found = await openBlob(blob, of: id, with: password, in: number, followsAMove: true), holds(number) else {
            return .gone
        }
        let end: OpenEnd
        switch found {
        case .ended(let ended):
            end = ended
        case .underAnotherPassword(let copy, let sessionPassword):
            guard let moved = await moveToSessionsPassword(id, copy, under: sessionPassword, in: number) else {
                return .gone
            }
            end = moved
        }
        let outcome = landOpen(end, of: id)
        if case .typed(let typed) = password, end == .opened {
            await adoptIfKeyringTakes(typed, in: number)
        }
        return outcome
    }

    /// A password that opens one note is the account's only if the keyring opens under it too: a left note's old
    /// password adopted would have the next Lock say the password was changed on another device.
    private func adoptIfKeyringTakes(_ typed: String, in number: UInt) async {
        guard session?.password == nil, await checkRecord(under: typed) == .opens else { return }
        if holds(number), session?.password == nil {
            session?.password = typed
        }
    }

    /// The keyring read runs beside the prompt the refusal already stands: it only tells whether the session's
    /// password is stale, and opening the note needs no server.
    private func checkStaleness(of password: String, refusedBy id: String, in number: UInt) {
        Task {
            guard await checkRecord(under: password) == .refuses, holds(number), session?.password == password else {
                return
            }
            session?.password = nil
            if session?.locked?.noteID == id, session?.locked?.failure == .lockedWithAnotherPassword {
                session?.locked?.failure = .changedElsewhere
            }
        }
    }

    /// A row that moved during the derivation is opened once more from the blob it moved to, read in the step that
    /// found the move; moved again, the open ends with a sentence and the Unlock under it tries again.
    private func openBlob(
        _ blob: Data, of id: String, with password: KeyPassword, in number: UInt, followsAMove: Bool = true
    ) async -> BlobOpen? {
        let opened: (text: String, key: LockedNoteKey)
        do {
            opened = try await runCrypto { try NotesCrypto.unlockLockedNote(blob, id: id, password: password.text) }
        } catch {
            logFailure(error)
            guard case .wrongPassword = Decisions.openEnd(refusedBy: error) else { return .ended(.unreadable) }
            switch password {
            case .typed(let typed):
                return await typedRefusal(of: typed, in: number).map(BlobOpen.ended)
            case .session(let sessionPassword):
                checkStaleness(of: sessionPassword, refusedBy: id, in: number)
                return .ended(.refused)
            }
        }
        guard holds(number) else { return nil }
        let stored: Data?
        do {
            stored = try lockedBlob(of: id)
        } catch {
            logFailure(error)
            return .ended(.rowUnreadable)
        }
        guard let stored else { return .ended(.gone) }
        guard stored == blob else {
            guard followsAMove else { return .ended(.moved) }
            return await openBlob(stored, of: id, with: password, in: number, followsAMove: false)
        }
        let copy = OpenCopy(key: opened.key, text: opened.text, blob: blob)
        if case .typed(let typed) = password, let current = session?.password, current != typed {
            return .underAnotherPassword(copy, sessionPassword: current)
        }
        session?.openCopies[id] = copy
        return .ended(.opened)
    }

    /// How an open the note refused under a typed password ends, or nil once the session ended.
    ///
    /// A typed password the note refuses may be the account's current one on a note locked with an earlier one.
    private func typedRefusal(of typed: String, in number: UInt) async -> OpenEnd? {
        let keyring: Decisions.KeyringCheck =
            typed == session?.password ? .opens : await checkRecord(under: typed)
        guard holds(number) else { return nil }
        let end = Decisions.typedOpenRefusal(keyring: keyring)
        if end == .refused, session?.password == nil {
            session?.password = typed
        }
        return end
    }

    /// Sealed again under the session's password, a note a change left behind stops being left, once the keyring
    /// opens under that password: another device may have changed it since, and the note would go to a password that
    /// is no longer the account's.
    ///
    /// Any other answer, and a seal or a write that fails, leaves the note open on the blob it had.
    private func moveToSessionsPassword(
        _ id: String, _ copy: OpenCopy, under current: String, in number: UInt
    ) async -> OpenEnd? {
        let keyring = await checkRecord(under: current)
        guard holds(number) else { return nil }
        if keyring == .refuses, session?.password == current {
            session?.password = nil
        }
        if keyring == .opens, session?.password == current {
            do {
                let sealed = try await runCrypto { try NotesCrypto.makeLockedNote(copy.text, id: id, password: current) }
                guard holds(number) else { return nil }
                guard try store.rewrapLockedBlobs([BlobChange(id: id, expected: copy.blob, blob: sealed.blob)]) == [id]
                else {
                    return .moved
                }
                session?.openCopies[id] = OpenCopy(key: sealed.key, text: copy.text, blob: sealed.blob)
                leftNotes.removeAll { $0.id == id }
                reloadNotes()
                scheduleSync()
                return .opened
            } catch {
                logFailure(error)
                guard holds(number) else { return nil }
            }
        }
        do {
            guard try lockedBlob(of: id) == copy.blob else { return .moved }
        } catch {
            logFailure(error)
            return .rowUnreadable
        }
        session?.openCopies[id] = copy
        return .opened
    }

    private func lockedBlob(of id: String) throws -> Data? {
        guard let row = try store.note(id: id), row.isLocked else { return nil }
        return row.blob
    }

    private func landOpen(_ end: OpenEnd, of id: String) -> OpenOutcome {
        session?.opening.remove(id)
        if end != .opened {
            sessionLog.log("the open of note \(id, privacy: .public) ended \(String(describing: end), privacy: .public)")
        }
        if end.asksForAnotherPassword, session?.locked?.noteID == id {
            session?.locked?.asksForPassword = true
        }
        switch end {
        case .opened:
            if session?.locked?.noteID == id {
                session?.locked = nil
            }
            return .opened
        case .gone:
            return .gone
        case .moved, .unreadable, .rowUnreadable, .wrongPassword, .refused, .unconfirmed:
            if session?.locked?.noteID == id {
                session?.locked?.failure = end.sentence
            }
            return end.sentence.map(OpenOutcome.failed) ?? .gone
        }
    }

    func delete(_ row: Note) {
        let clearedSelection = selectedNoteID == row.id
        let neighbor =
            idiom == .mac
            ? Decisions.selectionAfterDelete(deletedID: row.id, in: visibleNotes.map(\.id), selectedID: selectedNoteID)
            : nil
        let stored: Note
        do {
            guard let note = try store.note(id: row.id) else {
                reloadNotes()
                return
            }
            stored = note
            try store.deleteNote(id: row.id, now: nowMs())
        } catch {
            recordRefusal(.delete, error)
            return
        }
        endRefusal(of: .delete)
        offerUndo(UndoOffer(note: stored, clearedSelection: clearedSelection))
        reloadNotes()
        if clearedSelection {
            selectedNoteID = neighbor
        }
        scheduleSync()
    }

    private func offerUndo(_ offer: UndoOffer) {
        endUndoOffer()
        guard session != nil else { return }
        session?.undoOffer = offer
        undoTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.endUndoOffer()
        }
    }

    private func endUndoOffer() {
        undoTimer?.cancel()
        session?.undoOffer = nil
        endRefusal(of: .undo)
    }

    func undoDelete() {
        guard let offer = session?.undoOffer else { return }
        do {
            try store.restore(offer.note)
        } catch {
            recordRefusal(.undo, error)
            return
        }
        endUndoOffer()
        reloadNotes()
        if selectedNoteID == nil, offer.clearedSelection {
            selectedNoteID = offer.note.id
        }
        scheduleSync()
    }

    func appBecameActive() {
        switch phase {
        case .ready:
            syncAtOnce()
        case .noConnection:
            Task { await retryConnection() }
        case .unlock:
            rereadKeychain()
        case .checking, .setup:
            break
        }
    }

    /// The Keychain sentence says Notes will try again, and here it does.
    ///
    /// A device unlocked since the launch's read gives the key up now. Only a launch whose read failed reaches the
    /// unlock screen with the item in place, so any other unlock screen reads nothing here.
    private func rereadKeychain() {
        guard !isWorking, Decisions.keychainRoute(keychain.read()) == .ready else { return }
        actionError = nil
        beginSession(password: nil)
        phase = .ready
        Task { await syncNow() }
    }

    /// Only a session syncs: on the unlock and setup screens a sync reads "no key here" as a stale key and turns the
    /// screen's prompt into the stale-key one.
    func syncNow() async {
        guard let number = session?.number else { return }
        await landKeptCommit()
        guard holds(number) else { return }
        let answer = await sync.syncNow()
        guard holds(number) else { return }
        if case .needsUnlock = answer {
            await loseSession()
            return
        }
        session?.status = answer
        reconcileOpenCopies()
        reloadNotes()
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

    private func loseSession() async {
        sessionLog.log("the session ended: the sync answered needsUnlock")
        session = nil
        unlockPrompt = .changedElsewhere
        keychain.delete()
        undoTimer?.cancel()
        debouncedSync?.cancel()
        selectedNoteID = nil
        notes = []
        focusRequest = nil
        let record = await readRecord()
        await show(Decisions.keyringRoute(record, prompt: unlockPrompt))
    }

    private func reconcileOpenCopies() {
        guard var copies = session?.openCopies else { return }
        for (id, copy) in copies {
            let stored: Data?
            do {
                stored = try lockedBlob(of: id)
            } catch {
                storeLog.error("an open copy's row was not read: \(String(describing: error), privacy: .public)")
                stored = nil
            }
            if !copy.isCurrent(with: stored) {
                copies[id] = nil
            }
        }
        session?.openCopies = copies
    }

    private func reloadNotes() {
        do {
            notes = try store.notes()
        } catch {
            recordRefusal(.read, error)
            return
        }
        endRefusal(of: .read)
        setUpDetail()
    }

    /// A derivation is slow enough to be felt on the main actor, so it runs off it.
    private nonisolated func runCrypto<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }
}

func nowMs() -> Int {
    Int(Date.now.timeIntervalSince1970 * 1000)
}
