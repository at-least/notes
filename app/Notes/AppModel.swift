import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import Observation
import Synchronization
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
    case changedLeftNotes(updatedAt: [Int], now: Int, locale: Locale, calendar: Calendar)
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
        case .changedLeftNotes(updatedAt: let times, let now, let locale, let calendar):
            return Self.changedLeftNotes(times, now: now, locale: locale, calendar: calendar)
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

    private static func changedLeftNotes(_ times: [Int], now: Int, locale: Locale, calendar: Calendar) -> String {
        let sorted = times.sorted()
        let listed = sorted.map { Note.relativeDate(of: $0, now: now, locale: locale, calendar: calendar) }
        if sorted.count == 1 {
            return "Notes changed the password. One locked note still has the password it was locked with: the one "
                + "last edited \(listed[0]). To move it to the new password, open it with that password."
        }
        return "Notes changed the password. \(sorted.count) locked notes still have the password they were locked "
            + "with: the ones last edited \(listed.joined(separator: ", ")). To move them to the new password, open "
            + "each with that password."
    }
}

/// The waits the model keeps, given at its making: a test passes short ones.
struct Waits {
    /// macOS 27.2, measured 2026-12-01: a scene content swap before the window's first paint drops the window.
    var launchFloor: Duration
    var syncDelay: Duration
    var undoOffer: Duration
    var recheck: Duration

    static let standard = Waits(
        launchFloor: .seconds(1), syncDelay: .seconds(2), undoOffer: .seconds(5), recheck: .seconds(5))
}

/// The screen, each with the state only it has: leaving a screen drops its state with it.
enum Route {
    case launching
    case noConnection(UnlockPrompt)
    case setup(FormState)
    case unlock(UnlockPrompt, KeyringResponse, FormState)
    case notes(Session)
    /// A stale key ended the session: the notes screen stands empty until a read of the record names the next one.
    case ending
}

/// What the unlock screen asks under, carried from the launch through the no-connection screen.
struct UnlockPrompt: Equatable {
    let prompt: Message
    /// Stands in the unlock form's red line until a password is tried.
    let keychainFailure: Message?

    static let firstDevice = UnlockPrompt(prompt: .unlockFirstDevicePrompt, keychainFailure: nil)
    static let keychainUnreadable = UnlockPrompt(prompt: .unlockPasswordPrompt, keychainFailure: .unlockKeychainUnreadable)
    static let changedElsewhere = UnlockPrompt(prompt: .changedElsewhere, keychainFailure: nil)
}

struct FormState: Equatable {
    var isWorking = false
    var failure: Message?
}

struct OpenCopy: Equatable {
    var key: LockedNoteKey
    var text: String
    var blob: Data
}

enum Seal: Equatable {
    case pressing(noteID: String)
    case refused(noteID: String, failure: Message)
    case sheet(LockSheet)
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

/// The selected note's locked state: it stands only while its row is locked and not open.
struct LockedState: Equatable {
    var failure: Message?
    var asksForPassword = false
    var isRelocked = false
}

struct LockedLine: Equatable {
    var failure: Message?
    var isWorking = false
}

/// What the detail shows of the selected note.
enum Detail: Equatable {
    case plain(text: String)
    case copy(text: String)
    /// The "Locked Note" look with Unlock: a note this session sealed, or locked again from its copy.
    case lockedLook(LockedLine)
    /// Opens by itself with the session's password; a failure offers Unlock.
    case opening(LockedLine)
    case prompt(LockedLine)

    var text: String? {
        switch self {
        case .plain(let text), .copy(let text):
            return text
        case .lockedLook, .opening, .prompt:
            return nil
        }
    }

    var lockedLine: LockedLine? {
        switch self {
        case .plain, .copy:
            return nil
        case .lockedLook(let line), .opening(let line), .prompt(let line):
            return line
        }
    }
}

/// Leaving a note drops all of it.
struct Selected {
    let id: String
    var locked: LockedState?
    /// The typing of an edit the store refused.
    var unsaved: String?
    /// The text of the last edit handed to the store while no read of the list holds it yet: the editor shows it
    /// over the row's text, which a read that started before the edit's write may still hold.
    var typed: String?
    /// Each New Note press over this note is a new number, so an editor already showing it tells a press from the
    /// one before.
    var focus: UInt?
    var showsPreview = false
}

struct UndoOffer: Equatable {
    let note: Note
    let clearedSelection: Bool
    /// Its timer ends this offer only: a later delete's offer has another.
    let token = UUID()
}

/// A note a change left on the password it was locked with, named while its row holds the blob the change left.
struct LeftNote: Equatable {
    let id: String
    let blob: Data
}

enum StoreRefusal: Equatable {
    case create
    case delete
    case undo
    case read

    var message: Message {
        switch self {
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

/// A change's write the store refused, retried before every sync and every change.
struct KeptCommit: Equatable {
    let current: String
    let new: String
    let notes: [RewrappedNote]
}

struct ChangeForm: Equatable {
    var isShown = false
    var isWorking = false
    var failure: Message?
}

/// The one clock rows are dated by, the fake server's included.
func millisecondsSince1970() -> Int {
    Int(Date.now.timeIntervalSince1970 * 1000)
}

enum ChangeEnd: Equatable {
    /// The record took the new password; the commit and its settle are still to run.
    case recordTook(new: String)
    case finished
    case noRecord
    case failed(Message)
    /// Another device changed the record first.
    case beaten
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

enum OpenEnd: Equatable {
    case opened
    case moved
    case gone
    case unreadable
    case rowUnreadable
    case wrongPassword
    /// The note refused a password the record takes: it was locked with another. A typed one is adopted when the
    /// session holds none.
    case refused(adopting: String?)
    /// The note refused a typed password and the record could not say whether it is the account's.
    case unconfirmed(Message)
}

/// The session's password after a flow's answer.
enum PasswordEdit: Equatable {
    case keep
    case set(String)
    /// Taken only when the session holds none.
    case adopt(String)
    case drop
    /// The record refused this password: dropped while the session still holds it.
    case stale(String)

    func applied(to held: String?) -> String? {
        switch self {
        case .keep:
            return held
        case .set(let password):
            return password
        case .adopt(let password):
            return held ?? password
        case .drop:
            return nil
        case .stale(let password):
            return held == password ? nil : held
        }
    }
}

enum SyncTrigger: Equatable {
    case none
    case soon
    case atOnce
}

struct Session {
    /// Memory only, never the Keychain: a device that holds only the Keychain key stays locked out.
    var password: String?
    var notes: [Note] = []
    var search = ""
    var selected: Selected?
    var openCopies: [String: OpenCopy] = [:]

    /// Opens `id` from `copy`: nothing typed on the copy before is shown over its text.
    mutating func show(_ copy: OpenCopy, for id: String) {
        openCopies[id] = copy
        if selected?.id == id {
            selected?.typed = nil
        }
    }

    mutating func closeCopy(_ id: String) {
        openCopies[id] = nil
        if selected?.id == id {
            selected?.typed = nil
        }
    }
    var sealedHere: [String: Data] = [:]
    var opening: Set<String> = []
    var seal: Seal?
    var change = ChangeForm()
    var keptCommit: KeptCommit?
    /// A kept commit's write and settle while they run: a change pressed meanwhile waits for them.
    var commitLanding: Task<Bool, Never>?
    var undoOffer: UndoOffer?
    var storeRefusal: StoreRefusal?
    var status: SyncStatus = .idle
    /// The last edit's wait: an edit after it restarts the wait.
    var syncWait: UUID?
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
    private(set) var route: Route = .launching
    /// Outlives a stale key; a relaunch ends it.
    private var leftNotes: [LeftNote] = []
    /// Bumped by every entry to a route: a result that began under another generation lands nothing.
    private var routeGeneration: UInt = 0
    /// The number of the last read of the list issued. The store reads side by side, so a later read may land
    /// first: one issued before it then lands nothing.
    private var lastListRead: UInt = 0
    /// The last act asked for, each begun once the one before it ended.
    private var lastAct: Task<Void, Never>?
    /// The notes whose open copy has a write of its own in flight.
    private var copyWrites: Set<String> = []

    private let store: LocalStore
    private let sync: Sync
    private let api: NotesAPI
    private let keychain: MasterKeychain
    private let idiom: Idiom
    private let waits: Waits
    /// The clock, locale and calendar every date the app writes is read by: sync's sentences, the list's rows and the
    /// left-notes sentence name a note by one date.
    private let now: @Sendable () -> Int
    private let locale: Locale
    private let calendar: Calendar

    /// Autoupdating by default: a zone or a language changed while the app runs reaches the next date written.
    init(
        api: NotesAPI, store: LocalStore, keychain: MasterKeychain, idiom: Idiom = Idiom.current,
        now: @escaping @Sendable () -> Int = millisecondsSince1970, locale: Locale = .autoupdatingCurrent,
        calendar: Calendar = .autoupdatingCurrent, waits: Waits = .standard
    ) {
        self.api = api
        self.keychain = keychain
        self.idiom = idiom
        self.store = store
        self.now = now
        self.locale = locale
        self.calendar = calendar
        self.waits = waits
        sync = Sync(
            store: store, api: api, locale: locale, calendar: calendar, now: now,
            masterKey: { () throws(KeychainReadFailure) -> SymmetricKey? in try keychain.masterKey() })
    }

    // MARK: What the screens read

    private var session: Session? {
        guard case .notes(let session) = route else { return nil }
        return session
    }

    var notes: [Note] {
        session?.notes ?? []
    }

    var selectedNoteID: String? {
        session?.selected?.id
    }

    var selectedNote: Note? {
        guard let session, let id = session.selected?.id else { return nil }
        return session.notes.first { $0.id == id }
    }

    var searchQuery: String {
        get { session?.search ?? "" }
        set { land(routeGeneration) { $0.search = newValue } }
    }

    var showsPreview: Bool {
        get { session?.selected?.showsPreview ?? false }
        set { land(routeGeneration) { $0.selected?.showsPreview = newValue } }
    }

    var focusRequest: UInt? {
        session?.selected?.focus
    }

    var visibleNotes: [Note] {
        guard let session, !session.search.isEmpty else { return notes }
        return session.notes.filter { note in
            guard let text = note.text else { return false }
            return text.localizedCaseInsensitiveContains(session.search)
        }
    }

    var detail: Detail? {
        guard let session, let selected = session.selected, let note = selectedNote else { return nil }
        if let copy = session.openCopies[note.id] {
            return .copy(text: selected.typed ?? selected.unsaved ?? copy.text)
        }
        if let text = note.text {
            return .plain(text: selected.typed ?? selected.unsaved ?? text)
        }
        return Decisions.lockedDetail(
            selected.locked ?? LockedState(), isSealedHere: isSealedHere(note.id), hasPassword: session.password != nil,
            isOpening: session.opening.contains(note.id))
    }

    func rowLines(of note: Note) -> Decisions.RowLines {
        Decisions.rowLines(
            text: note.text, updatedAt: note.updatedAt, isLocked: note.isLocked, now: now(), locale: locale,
            calendar: calendar)
    }

    func leftNotesMessage(updatedAt times: [Int]) -> Message {
        .changedLeftNotes(updatedAt: times, now: now(), locale: locale, calendar: calendar)
    }

    func isOpen(_ id: String) -> Bool {
        session?.openCopies[id] != nil
    }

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
        guard case .sheet(let sheet) = session?.seal else { return nil }
        return sheet
    }

    var hasVerifiedPassword: Bool {
        session?.password != nil
    }

    var changeForm: ChangeForm? {
        session?.change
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

    /// A refused edit's sentence, or a refused read's while a note is open: both stand under the note.
    var noteStoreFailure: Message? {
        guard let session, let selected = session.selected else { return nil }
        if selected.unsaved != nil {
            return .couldNotEdit
        }
        return session.storeRefusal == .read ? .couldNotRead : nil
    }

    var attentionLine: AttentionLine? {
        guard let session else { return nil }
        let underNote = session.storeRefusal == .read && session.selected != nil
        return AttentionLine(
            status: session.status,
            listFailure: underNote ? nil : session.storeRefusal?.message,
            changeNotFinished: session.keptCommit != nil,
            leftNotesUpdatedAt: leftNotesStillInList(session.notes),
            isUndoOffered: session.undoOffer != nil)
    }

    private func leftNotesStillInList(_ notes: [Note]) -> [Int] {
        leftNotes.compactMap { left in notes.first { $0.id == left.id && $0.blob == left.blob }?.updatedAt }
    }

    private func isSealedHere(_ id: String) -> Bool {
        guard let session, let sealed = session.sealedHere[id] else { return false }
        return session.notes.contains { $0.id == id && $0.blob == sealed }
    }

    var isLockNoteEnabled: Bool {
        let canLock: Bool
        switch detail {
        case .plain, .copy:
            canLock = true
        case .lockedLook, .opening, .prompt, nil:
            canLock = false
        }
        return Decisions.takesLockPress(canLock: canLock, seal: session?.seal)
    }

    /// A note is written only inside a session: one written before it begins is discarded by the session's start.
    var isNewNoteEnabled: Bool {
        session != nil
    }

    // MARK: The one door for every result

    /// The session's one writer, the password's included: a result that began under an earlier generation lands
    /// nothing, so every writer is handed the generation it began under and none writes after an await without it.
    @discardableResult
    private func land(
        _ generation: UInt, password edit: PasswordEdit = .keep, _ change: (inout Session) -> Void = { _ in }
    ) -> Bool {
        guard generation == routeGeneration, case .notes(var session) = route else { return false }
        session.password = edit.applied(to: session.password)
        change(&session)
        route = .notes(session)
        return true
    }

    private func enter(_ next: Route) {
        routeGeneration &+= 1
        route = next
    }

    // MARK: Launch, setup, unlock

    func start() async {
        guard case .launching = route else { return }
        let generation = routeGeneration
        #if os(macOS)
            async let next = launchRoute()
            try? await Task.sleep(for: waits.launchFloor)
            let destination = await next
        #else
            let destination = await launchRoute()
        #endif
        guard generation == routeGeneration else { return }
        await go(destination)
        await syncNow()
    }

    private func launchRoute() async -> Decisions.LaunchRoute {
        guard let prompt = Decisions.unlockPrompt(after: keychain.read()) else { return .notes }
        return Decisions.route(after: await readRecord(), prompt: prompt)
    }

    private func go(_ destination: Decisions.LaunchRoute) async {
        switch destination {
        case .notes:
            await enterNotes(password: nil)
        case .unlock(let prompt, let keyring):
            enter(.unlock(prompt, keyring, FormState(failure: prompt.keychainFailure)))
        case .setup:
            enter(.setup(FormState()))
        case .noConnection(let prompt):
            enter(.noConnection(prompt))
            keepRechecking(routeGeneration)
        }
    }

    /// The tailnet can come back without the app ever deactivating, so becoming active alone may never recheck.
    private func keepRechecking(_ generation: UInt) {
        let wait = waits.recheck
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: wait)
                guard let self, self.routeGeneration == generation else { return }
                await self.recheck(generation)
            }
        }
    }

    /// The screen stays while the read runs: a spinner would flicker over it every recheck while the tailnet is down.
    private func recheck(_ generation: UInt) async {
        guard generation == routeGeneration, case .noConnection(let prompt) = route else { return }
        let answer = await readRecord()
        guard generation == routeGeneration else { return }
        await go(Decisions.route(after: answer, prompt: prompt))
    }

    func beginSetup(password: String) async {
        guard case .setup(let form) = route, !form.isWorking else { return }
        let generation = routeGeneration
        route = .setup(FormState(isWorking: true))
        do {
            let (key, keyring) = try await runCrypto {
                let masterKey = NotesCrypto.makeMasterKey()
                let blob = try NotesCrypto.makeKeyring(masterKey: masterKey, password: password)
                return (masterKey, blob)
            }
            let outcome = try await api.putKeyring(baseVersion: 0, blob: keyring)
            guard generation == routeGeneration else { return }
            switch outcome {
            case .applied:
                keychain.save(key)
                await enterNotes(password: password)
                await syncNow()
            case .conflict:
                let answer = await readRecord()
                guard generation == routeGeneration else { return }
                let destination = Decisions.route(after: answer, prompt: .firstDevice)
                await go(destination)
                if case .unlock = destination {
                    await unlock(with: password)
                }
            }
        } catch {
            logFailure(error)
            guard generation == routeGeneration else { return }
            route = .setup(FormState(failure: Decisions.serverOutOfReach(after: error) ? .noConnection : .couldNotSetUp))
        }
    }

    func unlock(with password: String) async {
        guard case .unlock(let prompt, let keyring, let form) = route, !form.isWorking else { return }
        let generation = routeGeneration
        route = .unlock(prompt, keyring, FormState(isWorking: true))
        do {
            let masterKey = try await runCrypto { try NotesCrypto.unwrapKeyring(keyring.blob, password: password) }
            guard generation == routeGeneration else { return }
            keychain.save(masterKey)
            await enterNotes(password: password)
            await syncNow()
        } catch {
            logFailure(error)
            guard generation == routeGeneration else { return }
            route = .unlock(prompt, keyring, FormState(failure: Decisions.keyringFailure(error, failed: .wrongPassword)))
        }
    }

    /// The list is read, and each empty note discarded, before the screen is entered, so no frame of it shows the
    /// notes empty, an empty note, or no selection.
    private func enterNotes(password: String?) async {
        let generation = routeGeneration
        var rows: [Note] = []
        var refused: [(attempt: StoreRefusal, error: any Error)] = []
        do {
            rows = try await store.notes()
        } catch {
            refused.append((.read, error))
        }
        var shown: [Note] = []
        var discarded = false
        for note in rows {
            do {
                if note.text == "", try await store.discardEmptyNote(id: note.id, now: now()) {
                    discarded = true
                } else {
                    shown.append(note)
                }
            } catch {
                shown.append(note)
                refused.append((.delete, error))
            }
        }
        guard generation == routeGeneration else { return }
        enter(.notes(Session(password: password, notes: shown)))
        for refusal in refused {
            recordRefusal(refusal.attempt, refusal.error, routeGeneration)
        }
        if discarded {
            scheduleSync(routeGeneration)
        }
        if idiom == .mac {
            select(notes.first?.id)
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

    // MARK: Change the password

    func openChangeForm() {
        land(routeGeneration) {
            $0.change.isShown = true
            $0.change.failure = nil
        }
    }

    func closeChangeForm() {
        land(routeGeneration) { $0.change.isShown = false }
    }

    /// A kept commit lands first: its locked notes still open under the password before it, which this change's
    /// current password no longer opens.
    func changePassword(current: String, new: String) async {
        guard let session, !session.change.isWorking else { return }
        let generation = routeGeneration
        land(generation) {
            $0.change.isWorking = true
            $0.change.failure = nil
        }
        await landKeptCommit(generation)
        guard generation == routeGeneration else { return }
        if hasPendingCommit {
            landChange(.failed(.changeNotFinished), generation)
            return
        }
        await runChange(current: current, new: new, generation)
    }

    /// The kept commit is a store write alone, no derivation and no network, so each sync trigger retries it; a
    /// landing that runs is awaited, not begun again.
    private func landKeptCommit(_ generation: UInt) async {
        guard generation == routeGeneration, let session else { return }
        if let landing = session.commitLanding {
            _ = await landing.value
            return
        }
        guard let kept = session.keptCommit else { return }
        let landing = Task { await self.commit(kept, generation) }
        land(generation) { $0.commitLanding = landing }
        _ = await landing.value
        land(generation) { $0.commitLanding = nil }
    }

    private func runChange(current: String, new: String, _ generation: UInt) async {
        let keyring: KeyringResponse
        switch await readRecord() {
        case .present(let fetched):
            keyring = fetched
        case .missing(let answer):
            landChange(Decisions.changeEnd(answer), generation)
            return
        }
        let updated: Data
        do {
            // One call unwraps and rewraps, so the master key never enters the app's memory.
            updated = try await runCrypto {
                try NotesCrypto.changePassword(ofKeyring: keyring.blob, currentPassword: current, newPassword: new)
            }
        } catch {
            logFailure(error)
            landChange(.failed(Decisions.keyringFailure(error, failed: .couldNotChangePassword)), generation)
            return
        }
        guard generation == routeGeneration else { return }
        let rewrapped: [RewrappedNote]
        do {
            rewrapped = try await rewrapLockedNotes(current: current, new: new)
        } catch {
            logFailure(error)
            landChange(.failed(.couldNotChangePassword), generation)
            return
        }
        guard generation == routeGeneration else { return }
        let kept = KeptCommit(current: current, new: new, notes: rewrapped)
        let put: PutKeyringOutcome
        do {
            put = try await api.putKeyring(baseVersion: keyring.version, blob: updated)
        } catch {
            logFailure(error)
            let check = await checkRecord(under: new)
            if let message = Decisions.lostPutFailure(putError: error, keyring: check) {
                landChange(.failed(message), generation)
                return
            }
            return await commitAndFinish(kept, generation)
        }
        switch put {
        case .applied:
            await commitAndFinish(kept, generation)
        case .conflict:
            landChange(.beaten, generation)
        }
    }

    /// The new password stands once the record took it, though the commit be refused: a kept commit that lands later
    /// leaves the session's password as checks since then left it.
    private func commitAndFinish(_ kept: KeptCommit, _ generation: UInt) async {
        guard landChange(.recordTook(new: kept.new), generation), await commit(kept, generation) else { return }
        landChange(.finished, generation)
    }

    /// A form closed while its change ran keeps no failure: nothing would show it, and the next opening starts clean.
    @discardableResult
    private func landChange(_ end: ChangeEnd, _ generation: UInt) -> Bool {
        let outcome = Decisions.changeOutcome(end)
        guard
            land(
                generation, password: outcome.password,
                { session in
                    session.change.isWorking = outcome.isWorking
                    session.change.failure = session.change.isShown ? outcome.failure : nil
                    session.change.isShown = session.change.isShown && !outcome.closesForm
                })
        else { return false }
        trigger(outcome.sync, generation)
        return true
    }

    /// Rewraps in a task group: one note after another would hold the form for every note's derivations.
    private func rewrapLockedNotes(current: String, new: String) async throws -> [RewrappedNote] {
        let copies = session?.openCopies ?? [:]
        let locked = try await store.notes().filter(\.isLocked)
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
                        let key = try await self.runCrypto {
                            try NotesCrypto.makeLockedNoteKey(id: row.id, password: new)
                        }
                        let newBlob = try NotesCrypto.sealLockedNote(copy.text, key: key)
                        return RewrappedNote(id: row.id, oldBlob: oldBlob, newBlob: newBlob, key: key)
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
                    let key = try await self.runCrypto {
                        try NotesCrypto.makeLockedNoteKey(id: row.id, password: new)
                    }
                    let newBlob = try NotesCrypto.sealLockedNote(text, key: key)
                    return RewrappedNote(id: row.id, oldBlob: oldBlob, newBlob: newBlob, key: nil)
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

    /// False only when the session ended before the commit and its settle did. The sync follows the write and the
    /// settle each: the server holds the old blobs under a password its record no longer has.
    private func commit(_ kept: KeptCommit, _ generation: UInt) async -> Bool {
        guard generation == routeGeneration else { return false }
        let written: [String]
        do {
            written = try await store.rewrapLockedBlobs(
                kept.notes.map { BlobChange(id: $0.id, expected: $0.oldBlob, blob: $0.newBlob) })
        } catch {
            storeLog.error("commit's rewrapped blobs were refused: \(storeErrorDescription(error), privacy: .public)")
            land(generation) { $0.keptCommit = kept }
            return true
        }
        land(generation) { session in
            session.keptCommit = nil
            for note in kept.notes where written.contains(note.id) {
                Self.adopt(note.newBlob, key: note.key, of: note.id, in: &session)
            }
            session.selected?.locked = nil
        }
        await readList(generation)
        await setUpDetail(generation)
        scheduleSync(generation)
        guard let left = await settle(notes.filter(\.isLocked), written: written, kept: kept, generation) else {
            return false
        }
        leftNotes = left
        await readList(generation)
        await setUpDetail(generation)
        scheduleSync(generation)
        return true
    }

    /// A blob this device writes for a row takes over its copy (given the copy's new key) and its seal here.
    private static func adopt(_ blob: Data, key: LockedNoteKey?, of id: String, in session: inout Session) {
        if let key, session.openCopies[id] != nil {
            session.openCopies[id]?.key = key
            session.openCopies[id]?.blob = blob
        }
        if session.sealedHere[id] != nil {
            session.sealedHere[id] = blob
        }
    }

    private func settle(_ rows: [Note], written: [String], kept: KeptCommit, _ generation: UInt) async -> [LeftNote]? {
        var left: [LeftNote] = []
        for row in rows where !written.contains(row.id) {
            guard let blob = row.blob else {
                preconditionFailure("a living locked row holds its blob (the store's CHECK); \(row.id) has none")
            }
            do {
                let text = try await runCrypto {
                    try NotesCrypto.unlockLockedNote(blob, id: row.id, password: kept.current).text
                }
                guard generation == routeGeneration else { return nil }
                let key = try await runCrypto {
                    try NotesCrypto.makeLockedNoteKey(id: row.id, password: kept.new)
                }
                guard generation == routeGeneration else { return nil }
                let sealed = try NotesCrypto.sealLockedNote(text, key: key)
                guard try await store.rewrapLockedBlobs([BlobChange(id: row.id, expected: blob, blob: sealed)]) == [row.id]
                else {
                    left.append(LeftNote(id: row.id, blob: blob))
                    continue
                }
                land(generation) { Self.adopt(sealed, key: key, of: row.id, in: &$0) }
            } catch {
                let failure = "a change left the locked note \(row.id) on the password it was locked with: \(error)"
                storeLog.error("\(failure, privacy: .public)")
                left.append(LeftNote(id: row.id, blob: blob))
            }
        }
        return left
    }

    // MARK: The list, selection, edits

    /// Selects `id` at once. The note left is discarded and the detail read as an act, after the acts before it.
    func select(_ id: String?) {
        guard let session, session.selected?.id != id else { return }
        let generation = routeGeneration
        let left = session.selected?.id
        land(generation) { session in
            session.selected = id.map { Selected(id: $0) }
            if case .refused(let refused, _) = session.seal, refused == left {
                session.seal = nil
            }
        }
        act {
            if let left, await self.discard(left, generation) {
                await self.readList(generation)
                self.scheduleSync(generation)
            }
            await self.setUpDetail(generation)
        }
    }

    func openNewNote() async {
        guard session != nil else { return }
        let generation = routeGeneration
        land(generation) { $0.search = "" }
        if let open = selectedNote, open.text == "" {
            land(generation) { session in
                let asked = session.selected?.focus ?? 0
                session.selected?.showsPreview = false
                session.selected?.focus = asked + 1
            }
            return
        }
        let id = UUID().uuidString.lowercased()
        do {
            try await store.createNote(id: id, text: "", now: now())
        } catch {
            recordRefusal(.create, error, generation)
            return
        }
        endRefusal(of: .create, generation)
        await readList(generation)
        await setUpDetail(generation)
        guard generation == routeGeneration else { return }
        select(id)
        land(generation) { $0.selected?.focus = 1 }
    }

    private func recordRefusal(_ attempt: StoreRefusal, _ error: any Error, _ generation: UInt) {
        storeLog.error(
            "the store refused the \(String(describing: attempt), privacy: .public): \(storeErrorDescription(error), privacy: .public)"
        )
        land(generation) { $0.storeRefusal = attempt }
    }

    private func endRefusal(of attempt: StoreRefusal, _ generation: UInt) {
        land(generation) { session in
            if session.storeRefusal == attempt {
                session.storeRefusal = nil
            }
        }
    }

    /// True when an empty note was discarded.
    private func discard(_ id: String, _ generation: UInt) async -> Bool {
        do {
            return try await store.discardEmptyNote(id: id, now: now())
        } catch {
            recordRefusal(.delete, error, generation)
            return false
        }
    }

    /// Runs an act once the acts asked for before it ended, so the store hears them in the order made: a Task started
    /// for each reaches it in no set order (two started one after the other were seen reversed). An act asked for in
    /// a session that ended before its turn is not run: it would land in the next one.
    func act(_ act: @escaping @MainActor () async -> Void) {
        let generation = routeGeneration
        let before = lastAct
        lastAct = Task {
            await before?.value
            guard generation == routeGeneration else { return }
            await act()
        }
    }

    /// Returns once every act asked for so far ended.
    func settled() async {
        await lastAct?.value
    }

    /// An edit typed: shown at once over the row's text or the open copy's, and written as an act.
    func editTyped(id: String, to text: String) {
        land(routeGeneration) { session in
            guard session.selected?.id == id else { return }
            session.selected?.typed = text
        }
        act { await self.saveEdit(id: id, to: text) }
    }

    func saveEdit(id: String, to text: String) async {
        let generation = routeGeneration
        let written: Bool
        do {
            written = try await write(id: id, to: text, generation)
        } catch {
            storeLog.error("the store refused an edit: \(storeErrorDescription(error), privacy: .public)")
            land(generation) { session in
                if session.selected?.id == id {
                    session.selected?.unsaved = text
                    if session.selected?.typed == text {
                        session.selected?.typed = nil
                    }
                }
            }
            return
        }
        guard written else {
            land(generation) { session in
                if session.selected?.id == id, session.selected?.typed == text {
                    session.selected?.typed = nil
                }
            }
            return
        }
        land(generation) { session in
            if session.selected?.id == id {
                session.selected?.unsaved = nil
            }
        }
        await readList(generation)
        await setUpDetail(generation)
        scheduleSync(generation)
    }

    /// False when the row moved meanwhile (locked, deleted, gone, or a copy's blob replaced): the keystroke is dropped.
    private func write(id: String, to text: String, _ generation: UInt) async throws -> Bool {
        if session?.openCopies[id] != nil {
            // A change's commit gives an open copy its new blob: one that came while this write waited is written
            // against once more.
            copyWrites.insert(id)
            defer { copyWrites.remove(id) }
            for _ in 1...2 {
                guard let copy = session?.openCopies[id] else { break }
                let blob = try NotesCrypto.sealLockedNote(text, key: copy.key)
                if try await store.replaceLockedBlobs(
                    [BlobChange(id: id, expected: copy.blob, blob: blob)], now: now()
                ) == [id] {
                    // The copy was closed or given another blob meanwhile (a relock): the row keeps what was written.
                    land(generation) { session in
                        guard session.openCopies[id]?.blob == copy.blob else { return }
                        session.openCopies[id] = OpenCopy(key: copy.key, text: text, blob: blob)
                        if session.selected?.typed == text {
                            session.selected?.typed = nil
                        }
                        Self.adopt(blob, key: nil, of: id, in: &session)
                    }
                    return true
                }
                if session?.openCopies[id]?.blob == copy.blob { break }
            }
            land(generation) { $0.closeCopy(id) }
            await readList(generation)
            await setUpDetail(generation)
            return false
        }
        guard try await store.setText(id: id, text: text, now: now()) else {
            await readList(generation)
            await setUpDetail(generation)
            return false
        }
        return true
    }

    // MARK: Lock

    func pressLock() {
        guard let note = selectedNote, isLockNoteEnabled, let session else { return }
        let generation = routeGeneration
        switch Decisions.lockRoute(noteIsOpen: isOpen(note.id), verifiedPassword: session.password) {
        case .relock:
            land(generation) { session in
                session.closeCopy(note.id)
                session.selected?.locked = LockedState(isRelocked: true)
            }
        case .sheet:
            land(generation) { $0.seal = .sheet(LockSheet(noteID: note.id)) }
        case .sealWithVerified(let password):
            land(generation) { $0.seal = .pressing(noteID: note.id) }
            Task {
                await runSeal(of: note.id, with: .session(password), generation)
            }
        }
    }

    func lockSheetDismissed() {
        land(routeGeneration) { session in
            if case .sheet(let sheet) = session.seal, !sheet.isWorking {
                session.seal = nil
            }
        }
    }

    func submitLockSheet(noteID: String, password: String) async {
        guard case .sheet(let sheet) = session?.seal, sheet.noteID == noteID, !sheet.isWorking else { return }
        let generation = routeGeneration
        land(generation) { $0.seal = .sheet(LockSheet(noteID: noteID, isWorking: true)) }
        await runSeal(of: noteID, with: .typed(password), generation)
    }

    private func runSeal(of id: String, with password: KeyPassword, _ generation: UInt) async {
        let keyring: KeyringResponse
        switch await readRecord() {
        case .present(let fetched):
            keyring = fetched
        case .missing(let answer):
            return await landSeal(Decisions.sealEnd(answer), made: nil, of: id, with: password, generation)
        }
        do {
            _ = try await runCrypto { try NotesCrypto.unwrapKeyring(keyring.blob, password: password.text) }
        } catch {
            logFailure(error)
            return await landSeal(Decisions.sealEnd(verificationFailed: error), made: nil, of: id, with: password, generation)
        }
        do {
            let key = try await runCrypto { try NotesCrypto.makeLockedNoteKey(id: id, password: password.text) }
            guard generation == routeGeneration else { return }
            let made = Mutex<Data?>(nil)
            let sealed = try await store.sealPlainNote(id: id, now: now()) { text in
                let blob = try NotesCrypto.sealLockedNote(text, key: key)
                made.withLock { $0 = blob }
                return blob
            }
            await landSeal(
                sealed ? .sealed : .gone, made: sealed ? made.withLock { $0 } : nil, of: id, with: password, generation)
        } catch {
            logFailure(error)
            await landSeal(.failed, made: nil, of: id, with: password, generation)
        }
    }

    private func landSeal(_ end: SealEnd, made blob: Data?, of id: String, with password: KeyPassword, _ generation: UInt) async {
        let outcome = Decisions.sealOutcome(end, of: id, password: password, selectedID: selectedNoteID)
        guard
            land(
                generation, password: outcome.password,
                { session in
                    session.seal = outcome.seal
                    session.sealedHere[id] = blob ?? session.sealedHere[id]
                })
        else { return }
        await readList(generation)
        await setUpDetail(generation)
        trigger(outcome.sync, generation)
    }

    // MARK: Open a locked note

    private func setUpDetail(_ generation: UInt) async {
        guard generation == routeGeneration, let session, let selected = session.selected, let note = selectedNote
        else { return }
        let setup = Decisions.detailSetup(
            isLocked: note.isLocked, hasCopy: isOpen(note.id), standing: selected.locked,
            isSealedHere: isSealedHere(note.id), hasPassword: session.password != nil,
            isOpening: session.opening.contains(note.id))
        land(generation) { $0.selected?.locked = setup.state }
        guard setup.startsOpen, let password = session.password, let blob = await beginOpen(note.id, generation) else { return }
        Task {
            await finishOpen(note.id, from: blob, with: .session(password), generation)
        }
    }

    func openLockedNote(id: String, password: String) async {
        let generation = routeGeneration
        guard let blob = await beginOpen(id, generation) else { return }
        await finishOpen(id, from: blob, with: .typed(password), generation)
    }

    func openLockedNote(id: String) async {
        let generation = routeGeneration
        guard let password = session?.password, let blob = await beginOpen(id, generation) else { return }
        await finishOpen(id, from: blob, with: .session(password), generation)
    }

    /// The blob an open derives from, or nil when no open begins: one open per note, for the selected note's
    /// locked state alone.
    private func beginOpen(_ id: String, _ generation: UInt) async -> Data? {
        guard let session, session.selected?.id == id, session.selected?.locked != nil, !session.opening.contains(id)
        else { return nil }
        land(generation) { session in
            session.opening.insert(id)
            session.selected?.locked?.failure = nil
        }
        do {
            if let blob = try await lockedBlob(of: id) {
                return blob
            }
            landOpen(.gone, of: id, generation)
        } catch {
            logFailure(error)
            landOpen(.rowUnreadable, of: id, generation)
        }
        return nil
    }

    /// A row that moved during the derivation is opened once more from the blob it moved to; moved again, the open
    /// ends with a sentence and the Unlock under it tries again.
    private func finishOpen(_ id: String, from first: Data, with password: KeyPassword, _ generation: UInt) async {
        var blob = first
        var end = OpenEnd.moved
        for attempt in 1...2 {
            let opened: (text: String, key: LockedNoteKey)
            do {
                let deriving = blob
                opened = try await runCrypto { try NotesCrypto.unlockLockedNote(deriving, id: id, password: password.text) }
            } catch {
                logFailure(error)
                let refusedBy = Decisions.openEnd(refusedBy: error)
                // Checked beside the prompt the refusal already stands, since opening needs no server.
                if refusedBy == .wrongPassword, case .session(let held) = password {
                    Task { await checkStaleness(of: held, refusedBy: id, generation) }
                }
                guard let refused = await refusal(refusedBy, of: password, generation) else { return }
                end = refused
                break
            }
            guard generation == routeGeneration else { return }
            let stored: Data?
            do {
                stored = try await lockedBlob(of: id)
            } catch {
                logFailure(error)
                end = .rowUnreadable
                break
            }
            guard let stored else {
                end = .gone
                break
            }
            guard stored == blob else {
                blob = stored
                end = .moved
                if attempt == 1 { continue } else { break }
            }
            let copy = OpenCopy(key: opened.key, text: opened.text, blob: blob)
            if case .typed(let typed) = password, let held = session?.password, held != typed {
                guard let moved = await moveToSessionsPassword(id, copy, under: held, generation) else { return }
                end = moved
            } else {
                land(generation) { $0.show(copy, for: id) }
                end = .opened
            }
            break
        }
        landOpen(end, of: id, generation)
        if case .typed(let typed) = password, end == .opened {
            await adoptIfRecordTakes(typed, generation)
        }
    }

    /// How an open the note refused ends, or nil once the session ended.
    ///
    /// A typed password the note refuses may be the account's current one on a note locked with an earlier one.
    private func refusal(_ refusedBy: OpenEnd, of password: KeyPassword, _ generation: UInt) async -> OpenEnd? {
        guard refusedBy == .wrongPassword else { return refusedBy }
        switch password {
        case .typed(let typed):
            let keyring: Decisions.KeyringCheck =
                typed == session?.password ? .opens : await checkRecord(under: typed)
            guard generation == routeGeneration else { return nil }
            return Decisions.typedOpenRefusal(keyring: keyring, typed: typed)
        case .session:
            return .refused(adopting: nil)
        }
    }

    private func checkStaleness(of password: String, refusedBy id: String, _ generation: UInt) async {
        let check = await checkRecord(under: password)
        guard check == .refuses else { return }
        land(generation, password: Decisions.passwordAfterCheck(check, of: .session(password))) { session in
            if session.selected?.id == id, session.selected?.locked?.failure == .lockedWithAnotherPassword {
                session.selected?.locked?.failure = .changedElsewhere
            }
        }
    }

    /// A password that opens one note is the account's only if the record opens under it too: a left note's old
    /// password adopted would have the next Lock say the password was changed on another device.
    private func adoptIfRecordTakes(_ typed: String, _ generation: UInt) async {
        guard session?.password == nil else { return }
        let check = await checkRecord(under: typed)
        land(generation, password: Decisions.passwordAfterCheck(check, of: .typed(typed)))
    }

    /// Sealed again under the session's password, a note a change left behind stops being left, once the record
    /// opens under that password: another device may have changed it since, and the note would go to a password that
    /// is no longer the account's.
    ///
    /// Any other answer, and a seal or a write that fails, leaves the note open on the blob it had.
    private func moveToSessionsPassword(
        _ id: String, _ copy: OpenCopy, under current: String, _ generation: UInt
    ) async -> OpenEnd? {
        let keyring = await checkRecord(under: current)
        guard land(generation, password: Decisions.passwordAfterCheck(keyring, of: .session(current))) else { return nil }
        if keyring == .opens, session?.password == current {
            do {
                let key = try await runCrypto { try NotesCrypto.makeLockedNoteKey(id: id, password: current) }
                guard generation == routeGeneration else { return nil }
                let sealed = try NotesCrypto.sealLockedNote(copy.text, key: key)
                guard try await store.rewrapLockedBlobs([BlobChange(id: id, expected: copy.blob, blob: sealed)]) == [id]
                else {
                    return .moved
                }
                land(generation) { $0.show(OpenCopy(key: key, text: copy.text, blob: sealed), for: id) }
                await readList(generation)
                await setUpDetail(generation)
                scheduleSync(generation)
                return .opened
            } catch {
                logFailure(error)
                guard generation == routeGeneration else { return nil }
            }
        }
        do {
            guard try await lockedBlob(of: id) == copy.blob else { return .moved }
        } catch {
            logFailure(error)
            return .rowUnreadable
        }
        land(generation) { $0.show(copy, for: id) }
        return .opened
    }

    private func lockedBlob(of id: String) async throws -> Data? {
        guard let row = try await store.note(id: id), row.isLocked else { return nil }
        return row.blob
    }

    private func landOpen(_ end: OpenEnd, of id: String, _ generation: UInt) {
        if end != .opened {
            sessionLog.log("the open of note \(id, privacy: .public) ended \(String(describing: end), privacy: .public)")
        }
        let selectedHere = session?.selected?.id == id
        let outcome = Decisions.openOutcome(end, standing: selectedHere ? session?.selected?.locked : nil)
        land(generation, password: outcome.password) { session in
            session.opening.remove(id)
            if selectedHere {
                session.selected?.locked = outcome.locked
            }
        }
    }

    // MARK: Delete and undo

    func delete(_ row: Note) async {
        guard let session else { return }
        let generation = routeGeneration
        let neighbor =
            idiom == .mac
            ? Decisions.selectionAfterDelete(deletedID: row.id, in: visibleNotes.map(\.id), selectedID: session.selected?.id)
            : nil
        let deleted: Note?
        do {
            deleted = try await store.deleteNote(id: row.id, now: now())
        } catch {
            recordRefusal(.delete, error, generation)
            return
        }
        guard let deleted else {
            await readList(generation)
            await setUpDetail(generation)
            return
        }
        endRefusal(of: .delete, generation)
        let clearedSelection = selectedNoteID == row.id
        offerUndo(UndoOffer(note: deleted, clearedSelection: clearedSelection), generation)
        land(generation) { $0.closeCopy(row.id) }
        await readList(generation)
        await setUpDetail(generation)
        if clearedSelection, generation == routeGeneration {
            select(neighbor)
        }
        scheduleSync(generation)
    }

    private func offerUndo(_ offer: UndoOffer, _ generation: UInt) {
        land(generation) { session in
            session.undoOffer = offer
            if session.storeRefusal == .undo {
                session.storeRefusal = nil
            }
        }
        let wait = waits.undoOffer
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            self?.land(generation) { session in
                guard session.undoOffer?.token == offer.token else { return }
                session.undoOffer = nil
                if session.storeRefusal == .undo {
                    session.storeRefusal = nil
                }
            }
        }
    }

    func undoDelete() async {
        guard let offer = session?.undoOffer else { return }
        let generation = routeGeneration
        do {
            try await store.restore(offer.note)
        } catch {
            recordRefusal(.undo, error, generation)
            return
        }
        land(generation) { session in
            guard session.undoOffer?.token == offer.token else { return }
            session.undoOffer = nil
            if session.storeRefusal == .undo {
                session.storeRefusal = nil
            }
        }
        await readList(generation)
        await setUpDetail(generation)
        guard generation == routeGeneration else { return }
        if selectedNoteID == nil, offer.clearedSelection {
            select(offer.note.id)
        }
        scheduleSync(generation)
    }

    // MARK: Becoming active, sync, a stale key

    func appBecameActive() async {
        switch route {
        case .notes:
            trigger(.atOnce, routeGeneration)
        case .noConnection:
            let generation = routeGeneration
            Task { await recheck(generation) }
        case .unlock(_, _, let form) where !form.isWorking:
            await unlockFromKeychain()
        case .launching, .setup, .unlock, .ending:
            break
        }
    }

    /// The Keychain sentence says Notes will try again, and here it does.
    ///
    /// A device unlocked since the launch's read gives the key up now. Only a launch whose read failed reaches the
    /// unlock screen with the item in place, so any other unlock screen reads nothing here.
    private func unlockFromKeychain() async {
        guard Decisions.unlockPrompt(after: keychain.read()) == nil else { return }
        await enterNotes(password: nil)
        trigger(.atOnce, routeGeneration)
    }

    /// Only a session syncs: on the unlock and setup screens a sync reads "no key here" as a stale key and turns the
    /// screen's prompt into the stale-key one.
    func syncNow() async {
        guard session != nil else { return }
        let generation = routeGeneration
        await landKeptCommit(generation)
        guard generation == routeGeneration else { return }
        let answer = await sync.syncNow()
        guard generation == routeGeneration else { return }
        if case .needsUnlock = answer {
            return await loseSession()
        }
        land(generation) { $0.status = answer }
        await readList(generation)
        await closeCopiesWhoseRowMoved(generation)
        await setUpDetail(generation)
    }

    /// Closes each copy whose row holds another blob than it was opened from (the server sent another), none, or
    /// cannot be read. A copy whose own write is in flight is left alone: its row already holds what it wrote.
    private func closeCopiesWhoseRowMoved(_ generation: UInt) async {
        for (id, copy) in session?.openCopies ?? [:] where !copyWrites.contains(id) {
            do {
                guard try await lockedBlob(of: id) == copy.blob else {
                    land(generation) { $0.closeCopy(id) }
                    continue
                }
            } catch {
                logFailure(error)
                land(generation) { $0.closeCopy(id) }
            }
        }
    }

    private func trigger(_ sync: SyncTrigger, _ generation: UInt) {
        guard generation == routeGeneration else { return }
        switch sync {
        case .none:
            break
        case .soon:
            scheduleSync(generation)
        case .atOnce:
            Task { await syncNow() }
        }
    }

    private func scheduleSync(_ generation: UInt) {
        let token = UUID()
        guard land(generation, { $0.syncWait = token }) else { return }
        let wait = waits.syncDelay
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, self.routeGeneration == generation, self.session?.syncWait == token else { return }
            await self.syncNow()
        }
    }

    private func loseSession() async {
        sessionLog.log("the session ended: the sync answered needsUnlock")
        keychain.delete()
        enter(.ending)
        let generation = routeGeneration
        let answer = await readRecord()
        guard generation == routeGeneration else { return }
        await go(Decisions.route(after: answer, prompt: .changedElsewhere))
    }

    // MARK: Reads

    /// True when the read landed.
    @discardableResult
    private func readList(_ generation: UInt) async -> Bool {
        guard generation == routeGeneration else { return true }
        lastListRead &+= 1
        let read = lastListRead
        do {
            let rows = try await store.notes()
            // Superseded by a read issued after it in the same session, which lands a list at least as new.
            guard read == lastListRead else { return true }
            land(generation) { session in
                session.notes = rows
                if let selected = session.selected,
                    rows.contains(where: { $0.id == selected.id && $0.text == selected.typed })
                {
                    session.selected?.typed = nil
                }
            }
        } catch {
            recordRefusal(.read, error, generation)
            return false
        }
        endRefusal(of: .read, generation)
        return true
    }

    /// A derivation is slow enough to be felt on the main actor, so it runs off it.
    private nonisolated func runCrypto<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: work).value
    }
}
