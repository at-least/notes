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

enum OpenOutcome: Equatable {
    case opened
    case gone
    case failed(Message)
}

/// How an open began: with the blob its derivation reads, or at the end it came to at once.
enum OpenStart {
    case deriving(Data)
    case ended(OpenOutcome)
}

struct OpenCopy: Equatable {
    var key: LockedNoteKey
    var text: String
    var blob: Data

    func isCurrent(with stored: Data?) -> Bool {
        stored == blob
    }
}

/// The one seal that runs or has failed.
///
/// A press seals with the session's password and the sheet with a typed one.
enum Seal: Equatable {
    case pressing(String)
    case refused(String, Message)
    case sheet(String, working: Bool = false, failure: Message? = nil)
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

struct LockedState: Equatable {
    let noteID: String
    var failure: Message?
    /// Kept through the failures after it: the session keeps its password here, and a typo alone would turn the
    /// detail to the state with no field.
    var asksForPassword = false
    var relocked = false
}

struct LockedDetail: Equatable {
    let noteID: String
    var justSealed: Bool
    var working = false
    var failure: Message?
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

struct Unsaved: Equatable {
    let noteID: String
    let text: String
}

/// Which attempt the store refused; its sentence and its place follow from the kind.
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

/// A locked row's blob, opened under the current password and sealed under the new one.
///
/// `key` is nil for a row opened by its password: the session holds no current copy of it to take the new key.
struct RewrappedNote: Equatable, Sendable {
    let id: String
    let oldBlob: Data
    let newBlob: Data
    let key: LockedNoteKey?
}

/// The commit a change made and the store refused, for the same button to land.
struct KeptCommit: Equatable, Sendable {
    let current: String
    let new: String
    let notes: [RewrappedNote]
}

enum ChangeEnd: Equatable {
    /// The commit and the settle both ended.
    case finished
    case noRecord
    /// The store refused the commit; its re-wrapped blobs are kept for the same button.
    case commitRefused(KeptCommit)
    case failed(Message)
    /// Another device changed the password first.
    case beaten

    var closesForm: Bool {
        switch self {
        case .finished, .noRecord:
            return true
        case .commitRefused, .failed, .beaten:
            return false
        }
    }
}

enum Change: Equatable {
    case running(KeptCommit?)
    case failed(Message)
    case keptCommit(KeptCommit)

    var keptCommit: KeptCommit? {
        switch self {
        case .keptCommit(let kept):
            return kept
        case .running(let kept):
            return kept
        case .failed:
            return nil
        }
    }

    /// The kept commit's sentence stands for a retry too, which leaves the form as it found it.
    var failure: Message? {
        switch self {
        case .failed(let message):
            return message
        case .keptCommit, .running:
            return keptCommit == nil ? nil : .changeNotFinished
        }
    }

    func ending(_ end: ChangeEnd) -> Change? {
        guard case .running = self else { return nil }
        switch end {
        case .finished, .noRecord:
            return nil
        case .commitRefused(let kept):
            return .keptCommit(kept)
        case .failed(let message):
            return .failed(message)
        case .beaten:
            return .failed(.changedElsewhere)
        }
    }

    /// A failure is the form's alone, heard only while a form stands to hear it; the kept commit's sentence outlives
    /// the form.
    func heard(formShown: Bool) -> Change? {
        if case .failed = self, !formShown {
            return nil
        }
        return self
    }
}

enum SealEnd: Equatable {
    case sealed
    /// Nothing was left to seal: the note was locked, deleted or gone by the time the seal wrote.
    case gone
    /// The server has no record; the press ends saying nothing and a sync starts at once.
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
    /// The row moved under the derivation: the copy is not kept.
    case moved
    case gone
    case unreadable
    /// The store did not give the row up, before the derivation or again after it, so no copy is kept.
    case rowUnreadable
    /// A typed password the blob refused. No record is read for a typed one.
    case wrongPassword
    /// The session's password is no typo: the record says whether the note or the password is the odd one.
    case refused(LockedDecisions.KeyringCheck)

    var sentence: Message? {
        switch self {
        case .opened, .moved, .gone:
            return nil
        case .unreadable:
            return .unlockNoteUnreadable
        case .rowUnreadable:
            return .couldNotUnlock
        case .wrongPassword:
            return .wrongPassword
        case .refused(let keyring):
            return LockedDecisions.verifiedOpenFailure(keyring: keyring)
        }
    }

    var asksForAnotherPassword: Bool {
        self == .refused(.opens)
    }
}

struct Session {
    /// What every run that awaits shows again before it writes: a result of an ended session is dropped.
    let number: UInt
    /// Memory only, never the Keychain: a device that holds only the Keychain key stays locked out.
    var password: String?
    var openCopies: [String: OpenCopy] = [:]
    /// The blob each seal of this session wrote, by note.
    var sealedHere: [String: Data] = [:]
    var opening: Set<String> = []
    var seal: Seal?
    var locked: LockedState?
    var change: Change?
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
            // The same selection assigned again is no leave.
            if selectedNoteID != oldValue {
                selectionChanged(from: oldValue)
            }
        }
    }
    var searchQuery = ""
    var showsPreview = false
    private(set) var unlockPrompt: Message = .unlockFirstDevicePrompt
    private(set) var pendingAutofocusID: String?
    private var session: Session?
    private(set) var isWorking = false
    private(set) var actionError: Message?
    private(set) var leftNotes: [LeftNote] = []
    private(set) var changePasswordFormShown = false

    var lockPress: LockPress? {
        switch session?.seal {
        case .pressing(let noteID):
            return LockPress(noteID: noteID, working: true)
        case .refused(let noteID, let failure):
            return LockPress(noteID: noteID, failure: failure)
        case .sheet, nil:
            return nil
        }
    }

    var lockSheet: LockSheet? {
        switch session?.seal {
        case .sheet(let noteID, let working, let failure):
            return LockSheet(noteID: noteID, working: working, failure: failure)
        case .pressing, .refused, nil:
            return nil
        }
    }

    var lockedDetail: LockedDetail? {
        guard let state = session?.locked else { return nil }
        return LockedDetail(
            noteID: state.noteID,
            justSealed: state.relocked || isSealedHere(state.noteID),
            working: session?.opening.contains(state.noteID) ?? false,
            failure: state.failure,
            asksForPassword: state.asksForPassword)
    }

    var hasVerifiedPassword: Bool {
        session?.password != nil
    }

    var changeWorking: Bool {
        if case .running = session?.change {
            return true
        }
        return false
    }

    var changeFailure: Message? {
        session?.change?.failure
    }

    var hasPendingCommit: Bool {
        session?.change?.keptCommit != nil
    }

    var undoOffer: UndoOffer? {
        session?.undoOffer
    }

    /// The kind of attempt the store refused last; `noteStoreFailure` and `attentionLine` say where it stands.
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

    init(
        api: NotesAPI, storeDirectory: URL, keychain: MasterKeychain, idiom: Idiom = Idiom.current
    ) throws {
        self.api = api
        self.keychain = keychain
        self.idiom = idiom
        store = try Self.makeStore(at: storeDirectory)
        // Autoupdating: a zone or a language changed while the app runs reaches the next sync.
        sync = Sync(
            store: store, api: api, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
            masterKey: { try keychain.masterKey() })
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
        let underNote = session?.storeRefusal?.standsUnderNote(selectedID: selectedNoteID) ?? false
        return AttentionLine.first(
            status: status,
            listFailure: underNote ? nil : session?.storeRefusal?.message,
            leftNotesUpdatedAt: leftNotesStillInList.map(\.updatedAt),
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

    /// True while the row is the locked one a seal of this session wrote: another device's pull ends it.
    private func isSealedHere(_ id: String) -> Bool {
        guard let sealed = session?.sealedHere[id] else { return false }
        return notes.contains { $0.id == id && $0.isLocked && $0.blob == sealed }
    }

    var lockNoteEnabled: Bool {
        LockedDecisions.takesLockPress(canLock: canLockSelectedNote, seal: session?.seal)
    }

    /// A run's result counts only while the session it began in stands: every awaited step shows this before it
    /// writes.
    private func holds(_ number: UInt) -> Bool {
        session?.number == number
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
            beginSession(password: nil)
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
                await enterReady(password: password)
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
            actionError = LockedDecisions.serverOutOfReach(after: error) ? .noConnection : .couldNotSetUp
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
            await enterReady(password: password)
        } catch {
            actionError = LockedDecisions.keyringFailure(error, failed: .wrongPassword)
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

    /// The server's password record, read once and answered in one of its four ways.
    private func readRecord() async -> RecordAnswer {
        do {
            switch try await api.getKeyring() {
            case .present(let keyring):
                return .present(keyring)
            case .absent:
                return .missing(.none)
            }
        } catch {
            return LockedDecisions.recordAnswer(readFailed: error)
        }
    }

    /// Whether the record on the server opens under a password, and otherwise what is wrong with it.
    private func checkRecord(under password: String) async -> LockedDecisions.KeyringCheck {
        let record = await readRecord()
        guard case .present(let keyring) = record else {
            return record == .missing(.unreachable) ? .unreachable : .unknown
        }
        do {
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(keyring.blob, password: password) }
            return .opens
        } catch {
            return LockedDecisions.keyringCheck(unwrapFailed: error)
        }
    }

    /// The session's verified password is never a source here: a form that replaces the password stands on what the
    /// person types now.
    @discardableResult
    func changePassword(current: String, new: String) async -> Bool {
        guard let number = session?.number, !changeWorking, !hasPendingCommit else { return false }
        session?.change = .running(nil)
        return await runChange(current: current, new: new, in: number)
    }

    /// Lands the commit the store refused: nothing typed is read, no derivation runs and the server is not asked.
    @discardableResult
    func retryKeptCommit() async -> Bool {
        guard let number = session?.number, case .keptCommit(let kept)? = session?.change else { return false }
        session?.change = .running(kept)
        return await commit(kept, in: number)
    }

    private func runChange(current: String, new: String, in number: UInt) async -> Bool {
        let keyring: KeyringResponse
        switch await readRecord() {
        case .present(let fetched):
            keyring = fetched
        case .missing(let answer):
            return landChange(LockedDecisions.changeEnd(answer), in: number)
        }
        let updated: Data
        do {
            // One call unwraps and rewraps, so the master key never enters the app's memory.
            updated = try await runCrypto {
                try NotesCrypto.changePassword(keyring.blob, currentPassword: current, newPassword: new)
            }
        } catch {
            return landChange(.failed(LockedDecisions.keyringFailure(error, failed: .couldNotChangePassword)), in: number)
        }
        guard holds(number) else { return false }
        let rewrapped: [RewrappedNote]
        do {
            rewrapped = try await rewrapLockedNotes(current: current, new: new)
        } catch {
            return landChange(.failed(.couldNotChangePassword), in: number)
        }
        guard holds(number) else { return false }
        let kept = KeptCommit(current: current, new: new, notes: rewrapped)
        // The keyring goes first: with the local commit first, a sync in the window would push re-wrapped blobs no
        // keyring opens, lost on every other device.
        let put: PutKeyringOutcome
        do {
            put = try await api.putKeyring(baseVersion: keyring.version, blob: updated)
        } catch {
            // A lost response may follow a PUT that landed: a keyring that opens under the new password took it.
            let check = await checkRecord(under: new)
            guard holds(number) else { return false }
            if let message = LockedDecisions.lostPutFailure(putError: error, keyring: check) {
                return landChange(.failed(message), in: number)
            }
            return await commit(kept, in: number)
        }
        guard holds(number) else { return false }
        switch put {
        case .applied:
            return await commit(kept, in: number)
        case .conflict:
            return landChange(.beaten, in: number)
        }
    }

    private func landChange(_ end: ChangeEnd, in number: UInt) -> Bool {
        guard holds(number) else { return false }
        if end == .beaten {
            session?.password = nil
        }
        let heard = (session?.change?.ending(end))?.heard(formShown: changePasswordFormShown)
        session?.change = heard
        if case .noRecord = end {
            syncAtOnce()
        }
        return end.closesForm
    }

    func changePasswordFormOpened() {
        changePasswordFormShown = true
    }

    /// The form's closing takes its sentence; a change still running goes on, since the server was already sent.
    func changePasswordFormClosed() {
        changePasswordFormShown = false
        let heard = session?.change?.heard(formShown: false)
        session?.change = heard
    }

    /// Reads the store, since the list may miss a row a pull stored since it loaded, and rewraps in a task group:
    /// one note after another would hold the form for every note's derivations.
    private func rewrapLockedNotes(current: String, new: String) async throws -> [RewrappedNote] {
        let copies = session?.openCopies ?? [:]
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

    private func commit(_ kept: KeptCommit, in number: UInt) async -> Bool {
        // The new password stands though the commit was refused: the keyring on the server already verifies it.
        session?.password = kept.new
        let written: [String]
        do {
            written = try store.replaceLockedBlobs(
                kept.notes.map { BlobChange(id: $0.id, expected: $0.oldBlob, blob: $0.newBlob) }, now: nowMs())
        } catch {
            return landChange(.commitRefused(kept), in: number)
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
        return landChange(.finished, in: number)
    }

    /// A blob this device re-wrapped is the one its open copy edits under, and the one this session sealed.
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

    /// Every locked row the commit did not write, one after another.
    ///
    /// Nil once the session ended.
    private func settle(_ rows: [Note], written: [String], kept: KeptCommit, in number: UInt) async -> [LeftNote]? {
        var left: [LeftNote] = []
        for row in rows where !written.contains(row.id) {
            // A living locked row holds its blob (the store's CHECK).
            guard let blob = row.blob else {
                preconditionFailure("locked row \(row.id) has no blob")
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
                guard
                    try store.replaceLockedBlobs(
                        [BlobChange(id: row.id, expected: blob, blob: sealed.blob)], now: nowMs()
                    ) == [row.id]
                else {
                    left.append(LeftNote(id: row.id, updatedAt: row.updatedAt))
                    continue
                }
                adopt(sealed.blob, key: sealed.key, of: row.id)
            } catch {
                // Whatever kept the note on its password, the sentence is the same; the cause is logged.
                let failure = "a change left the locked note \(row.id) on the password it was locked with: \(error)"
                storeLog.error("\(failure, privacy: .public)")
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
            recordRefusal(.create)
            return
        }
        endRefusal(of: .create)
        reloadNotes()
        selectedNoteID = id
        pendingAutofocusID = id
    }

    private func recordRefusal(_ attempt: StoreRefusal) {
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
            recordRefusal(.delete)
        }
    }

    private func discardEmptyNotes() {
        for note in notes where note.text == "" {
            discardIfEmpty(note.id)
        }
    }

    private func selectionChanged(from left: String?) {
        pendingAutofocusID = nil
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
        guard let note = selectedNote, lockNoteEnabled, var standing = session else { return }
        switch LockedDecisions.lockRoute(noteIsOpen: isOpen(note.id), verifiedPassword: standing.password) {
        case .relock:
            // Nothing is written: every keystroke was already sealed into the store's blob.
            standing.openCopies[note.id] = nil
            standing.locked = LockedState(noteID: note.id, relocked: true)
            session = standing
        case .sheet:
            standing.seal = .sheet(note.id)
            session = standing
        case .sealWithVerified(let password):
            standing.seal = .pressing(note.id)
            session = standing
            let number = standing.number
            Task {
                await runSeal(of: note.id, with: .session(password), in: number)
            }
        }
    }

    /// The system dismissing the lock sheet.
    ///
    /// A sheet whose seal runs stays: the seal closes it when it ends.
    func lockSheetDismissed() {
        if case .sheet(_, false, _) = session?.seal {
            session?.seal = nil
        }
    }

    func submitLockSheet(password: String) async {
        guard let number = session?.number, case .sheet(let noteID, false, _) = session?.seal else { return }
        session?.seal = .sheet(noteID, working: true)
        await runSeal(of: noteID, with: .typed(password), in: number)
    }

    /// The keyring verifies the password first: a typo must not seal the note under a password nobody can recover.
    private func runSeal(of id: String, with password: KeyPassword, in number: UInt) async {
        let keyring: KeyringResponse
        switch await readRecord() {
        case .present(let fetched):
            keyring = fetched
        case .missing(let answer):
            return landSeal(LockedDecisions.sealEnd(answer), of: id, with: password, in: number)
        }
        do {
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(keyring.blob, password: password.text) }
        } catch {
            return landSeal(LockedDecisions.sealEnd(verificationFailed: error), of: id, with: password, in: number)
        }
        do {
            let key = try await runCrypto { try NotesCrypto.makeLockedNoteKey(id: id, password: password.text) }
            // The password was verified in the session that began this seal, and in no other: a stale key found
            // meanwhile leaves nothing sealed under a password the record may no longer verify.
            guard holds(number) else { return }
            let sealed = try store.sealPlainNote(id: id, now: nowMs()) { text in
                try NotesCrypto.sealLockedNote(text, key: key)
            }
            landSeal(sealed ? .sealed : .gone, of: id, with: password, in: number)
        } catch {
            landSeal(.failed, of: id, with: password, in: number)
        }
    }

    private func landSeal(_ end: SealEnd, of id: String, with password: KeyPassword, in number: UInt) {
        guard holds(number) else { return }
        if LockedDecisions.dropsTheSessionPassword(password, recordRefused: end == .refused) {
            session?.password = nil
        }
        if case .sealed = end {
            // The password a sheet's seal verified is the session's.
            session?.password = password.text
            session?.sealedHere[id] = try? store.note(id: id)?.blob
            reloadNotes()
            scheduleSync()
        }
        if case .noRecord = end {
            syncAtOnce()
        }
        switch LockedDecisions.sealLanding(end, of: id, password: password, selectedID: selectedNoteID) {
        case .ends:
            session?.seal = nil
        case .sheet(let failure):
            session?.seal = .sheet(id, failure: failure)
        case .press(let failure):
            session?.seal = .refused(id, failure)
        }
    }

    func saveEdit(id: String, to text: String) {
        let wrote: Bool
        if session?.openCopies[id] != nil {
            wrote = editOpenCopy(id: id, text: text)
        } else {
            wrote = editPlainNote(id: id, text: text)
        }
        if wrote {
            reloadNotes()
            scheduleSync()
        }
    }

    /// Written against the copy's blob, never the store's: a pull may have just written that one under another key.
    private func editOpenCopy(id: String, text: String) -> Bool {
        guard var copy = session?.openCopies[id] else { return false }
        do {
            let blob = try NotesCrypto.sealLockedNote(text, key: copy.key)
            guard
                try store.replaceLockedBlobs(
                    [BlobChange(id: id, expected: copy.blob, blob: blob)], now: nowMs()
                ) == [id]
            else {
                // The row moved under the copy: its key would seal edits into the other device's blob.
                session?.openCopies[id] = nil
                reloadNotes()
                return false
            }
            copy.text = text
            copy.blob = blob
            session?.openCopies[id] = copy
            sealedHereFollows(blob, of: id)
        } catch {
            recordRefusal(.edit)
            session?.unsaved = Unsaved(noteID: id, text: text)
            return false
        }
        session?.unsaved = nil
        endRefusal(of: .edit)
        return true
    }

    private func editPlainNote(id: String, text: String) -> Bool {
        do {
            guard try store.note(id: id) != nil, try store.setText(id: id, text: text, now: nowMs()) else {
                // Locked or deleted meanwhile: the list and the detail are read again from the store.
                reloadNotes()
                return false
            }
        } catch {
            recordRefusal(.edit)
            session?.unsaved = Unsaved(noteID: id, text: text)
            return false
        }
        session?.unsaved = nil
        endRefusal(of: .edit)
        return true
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

    /// The selected note's locked state, set up after every change of the selection and every read of the list.
    private func setUpDetail() {
        let lockedRow = selectedNote.flatMap { $0.isLocked ? $0.id : nil }
        let decision = Detail.decide(
            lockedRow: lockedRow,
            hasCopy: lockedRow.map { isOpen($0) } ?? false,
            standing: session?.locked,
            sealedHere: lockedRow.map { isSealedHere($0) } ?? false,
            hasPassword: hasVerifiedPassword,
            opening: lockedRow.map { session?.opening.contains($0) ?? false } ?? false)
        session?.locked = decision.state
        guard decision.startsOpen, let id = lockedRow, let password = session?.password, let number = session?.number,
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

    /// The open ends at once when its note is not the one whose locked state stands, its open already runs, or its
    /// row is gone or will not be read.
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
            return .ended(landOpen(.gone, of: id, with: password))
        } catch {
            return .ended(landOpen(.rowUnreadable, of: id, with: password))
        }
    }

    private func finishOpen(_ id: String, from blob: Data, with password: KeyPassword, in number: UInt) async -> OpenOutcome {
        let end = await openEnd(of: id, from: blob, with: password, in: number)
        guard holds(number), let end else { return .gone }
        return landOpen(end, of: id, with: password)
    }

    /// Nil once the session ended: no copy is kept and nothing is said.
    private func openEnd(of id: String, from blob: Data, with password: KeyPassword, in number: UInt) async -> OpenEnd? {
        let first = await openBlob(blob, of: id, with: password, in: number)
        guard case .moved = first, case .session = password, let again = try? lockedBlob(of: id) else { return first }
        // The row moved under the derivation: the session's password tries the blob the store holds now, once more.
        return await openBlob(again, of: id, with: password, in: number)
    }

    /// Keeps a copy only with the blob the store still holds after the derivation.
    private func openBlob(_ blob: Data, of id: String, with password: KeyPassword, in number: UInt) async -> OpenEnd? {
        let opened: (text: String, key: LockedNoteKey)
        do {
            opened = try await runCrypto { try NotesCrypto.unlockLockedNote(blob, id: id, password: password.text) }
        } catch {
            switch password {
            case .typed:
                return LockedDecisions.openEnd(refusedBy: error)
            case .session(let sessionPassword):
                guard case .wrongPassword = LockedDecisions.openEnd(refusedBy: error) else { return .unreadable }
                return .refused(await checkRecord(under: sessionPassword))
            }
        }
        guard holds(number) else { return nil }
        // The row can move while the derivation runs.
        let stored: Data
        do {
            stored = try lockedBlob(of: id) ?? Data()
        } catch {
            return .rowUnreadable
        }
        guard stored == blob else { return .moved }
        session?.openCopies[id] = OpenCopy(key: opened.key, text: opened.text, blob: blob)
        return .opened
    }

    private func lockedBlob(of id: String) throws -> Data? {
        guard let row = try store.note(id: id), row.isLocked else { return nil }
        return row.blob
    }

    private func landOpen(_ end: OpenEnd, of id: String, with password: KeyPassword) -> OpenOutcome {
        session?.opening.remove(id)
        if end.asksForAnotherPassword, session?.locked?.noteID == id {
            session?.locked?.asksForPassword = true
        }
        if LockedDecisions.dropsTheSessionPassword(password, recordRefused: end == .refused(.refuses)) {
            session?.password = nil
        }
        switch end {
        case .opened:
            if session?.locked?.noteID == id {
                session?.locked = nil
            }
            // A second password that opens one note is not the account's.
            if case .typed(let typed) = password, session?.password == nil {
                session?.password = typed
            }
            return .opened
        case .moved, .gone:
            return .gone
        case .unreadable, .rowUnreadable, .wrongPassword, .refused:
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
            ? Self.selectionAfterDelete(deletedID: row.id, in: visibleNotes.map(\.id), selectedID: selectedNoteID)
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
            recordRefusal(.delete)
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

    nonisolated static func selectionAfterDelete(
        deletedID: String, in visible: [String], selectedID: String?
    ) -> String? {
        guard selectedID == deletedID else { return nil }
        let remaining = visible.filter { $0 != deletedID }
        guard !remaining.isEmpty else { return nil }
        let index = visible.firstIndex { $0 == deletedID } ?? 0
        return remaining[min(index, remaining.count - 1)]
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
            try store.restoreNote(offer.note)
        } catch {
            recordRefusal(.undo)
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
        case .checking, .setup, .unlock:
            break
        }
    }

    /// Only a session syncs: on the unlock and setup screens a sync reads "no key here" as a stale key and turns the
    /// screen's prompt into the stale-key one.
    func syncNow() async {
        guard let number = session?.number else { return }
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
        session = nil
        unlockPrompt = .changedElsewhere
        keychain.delete()
        undoTimer?.cancel()
        debouncedSync?.cancel()
        selectedNoteID = nil
        notes = []
        pendingAutofocusID = nil
        let record = await readRecord()
        await show(LockedDecisions.keyringRoute(keyring: record.keyring, prompt: unlockPrompt))
    }

    /// A copy whose blob a sync replaced would seal edits under a key the new wrap does not hold: no password would
    /// open the note.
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
            recordRefusal(.read)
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
