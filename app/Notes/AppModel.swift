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
  sessionLog.error(
    "\(function, privacy: .public) failed: \(String(describing: error), privacy: .public)")
}

enum Message: Equatable {
  case noConnection
  case noConnectionScreen
  /// Sync says it of a sync (SyncMessages.otherForm).
  case otherForm
  case wrongPassword
  case couldNotSetUp
  case couldNotChangePassword
  case couldNotLock
  /// The press locked nothing of what was typed into the note, or not all of it.
  case lockedElsewhereFirst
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
  case cantReachServer
  case cantUseServer
  case cantOpenNotes
  case cantOpenNotesDetail
  case tryAgain
  case lockedNote
  case lockedConflictedCopy
  case changePasswordNeedsSetup
  case changePasswordNeedsUnlock
  case changePasswordNeedsConnection

  var text: String {
    switch self {
    case .noConnection:
      return "Notes can't reach the server. Connect to your tailnet and try again."
    case .noConnectionScreen:
      return "Connect to your tailnet. Notes will keep trying."
    case .otherForm:
      return "The server and this app are of different versions."
    case .wrongPassword:
      return "That password is incorrect. Try again."
    case .couldNotSetUp:
      return "Notes couldn't set your password. Try again."
    case .couldNotChangePassword:
      return "Notes couldn't change the password. Try again."
    case .couldNotLock:
      return "Notes couldn't lock the note. Try again."
    case .lockedElsewhereFirst:
      return "Another device locked this note first. "
        + "What you typed here may be in a conflicted copy that isn't locked."
    case .couldNotUnlock:
      return "Notes couldn't unlock the note. Try again."
    case .noConnectionToLock:
      return
        "Notes can't reach the server to lock this note. Connect to your tailnet and try again."
    case .keyringUnusable:
      return "The server's password record is damaged. "
        + "Notes can't sync, lock, unlock or change a password until it is repaired."
    case .changedElsewhere:
      return "Your password was changed on another device. Enter that password to continue."
    case .lockedWithAnotherPassword:
      return
        "This note wasn't locked with your current password. Enter the password it was locked with."
    case .changeNotFinished:
      return
        "Notes changed the password on the server, but couldn't update the locked notes on this device. "
        + "They still open with your old password. Notes will keep trying."
    case .changedLeftNotes(updatedAt: let times, let now, let locale, let calendar):
      return Self.changedLeftNotes(times, now: now, locale: locale, calendar: calendar)
    case .unlockKeychainUnreadable:
      return "Notes can't read its key in the Keychain. Unlock the device. Notes will try again."
    case .unlockNoteUnreadable:
      return
        "This note was locked by a newer version of Notes. Update Notes on this device to open it."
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
    case .cantReachServer:
      return "Can't Reach the Server"
    case .cantUseServer:
      return "Can't Use the Server"
    case .cantOpenNotes:
      return "Can't Open Notes"
    case .cantOpenNotesDetail:
      return "Notes can't open its notes on this device. Restart the device, then try again. "
        + "Notes that finished syncing are safe on the server."
    case .tryAgain:
      return "Try Again"
    case .lockedNote:
      return "Locked Note"
    case .lockedConflictedCopy:
      return "Locked Conflicted Copy"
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

  private static func changedLeftNotes(_ times: [Int], now: Int, locale: Locale, calendar: Calendar)
    -> String
  {
    let sorted = times.sorted()
    let listed = sorted.map {
      Note.relativeDate(of: $0, now: now, locale: locale, calendar: calendar)
    }
    if sorted.count == 1 {
      return
        "Notes changed the password. One locked note still has the password it was locked with: the one "
        + "last edited \(listed[0]). To move it to the new password, open it with that password."
    }
    return
      "Notes changed the password. \(sorted.count) locked notes still have the password they were locked "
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
  /// A quit's, for the acts left: longer than the ten seconds a store's write may wait for another program.
  var quit: Duration

  static let standard = Waits(
    launchFloor: .seconds(1), syncDelay: .seconds(2), undoOffer: .seconds(5), recheck: .seconds(5),
    quit: .seconds(15))
}

/// The screen, each with the state only it has: leaving a screen drops its state with it.
enum Route {
  case launching
  /// The server gave no answer that says whether there is a password; `says` is the sentence on the screen.
  case noConnection(UnlockPrompt, says: Message)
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
  static let keychainUnreadable = UnlockPrompt(
    prompt: .unlockPasswordPrompt, keychainFailure: .unlockKeychainUnreadable)
  static let changedElsewhere = UnlockPrompt(prompt: .changedElsewhere, keychainFailure: nil)
}

struct FormState: Equatable {
  var isWorking = false
  var failure: Message?
}

struct OpenCopy: Equatable {
  var key: LockedNoteKey
  var text: String
  var blob: LockedNote
}

enum Seal: Equatable {
  case pressing(noteID: String)
  case refused(noteID: String, failure: Message)
  case sheet(LockSheet)

  var noteID: String {
    switch self {
    case .pressing(let noteID), .refused(let noteID, _): noteID
    case .sheet(let sheet): sheet.noteID
    }
  }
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

  /// The note a key typed into this detail's editor is typed into.
  var editedNote: EditedNote {
    if case .copy = self { .openLocked } else { .plain }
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

/// What the editor held as a key was typed into it.
enum EditedNote: Equatable {
  case plain
  case openLocked
}

/// The edits typed one after another into one note, each over the one before: the first is typed over the text the
/// store gave the editor. An edit whose act runs once the note was left still belongs to its run, and a return to the
/// note while one waits goes on in it, in another editor.
@MainActor
final class EditRun {
  /// Known as the first edit was typed: by the time one is written, a sync may have locked a plain note, and the
  /// session's password opened it.
  let note: EditedNote
  /// What the store last held of the note as the editor knew it: the text the first edit was typed over, then each
  /// edit the store took. An edit the store refused is not in it, so the next one is written over what stood before.
  private(set) var held: String
  /// The edits whose write has not ended.
  private(set) var waiting = 0
  /// The conflict copy these edits go into, once one found the note locked by another device.
  private(set) var copy: TypedCopy?
  /// Whether the note's row took an edit, which a push can then have sent.
  private(set) var isStored = false

  init(in note: EditedNote, typedOver shown: String) {
    self.note = note
    held = shown
  }

  func begin() {
    waiting += 1
  }

  /// Ends the write of one edit, which left `text` in the note's row.
  func end(storing text: String) {
    waiting -= 1
    isStored = true
    held = text
  }

  func end(keptIn copy: TypedCopy) {
    waiting -= 1
    self.copy = copy
  }

  /// Ends the write of one edit that left nothing in the store: it was refused or dropped.
  func endUnwritten() {
    waiting -= 1
  }
}

private struct SealingPress {
  let noteID: String
  let task: Task<Void, Never>
  /// The note is sealed, or the press says why it is not.
  var hasEnded = false
}

/// How the turn of a seal's write ended.
private enum SealTurn {
  case sealed
  /// Another device had locked the note, whose row is `beside`, and what was typed into it before the press is in this
  /// note of its own.
  case typedInto(TypedCopy, beside: Note?)
  case ended
}

/// How the write of an edit ended.
private enum EditEnd {
  /// The note holds the text.
  case stored
  /// Another device locked the note, and a note of its own holds the text.
  case kept(in: TypedCopy)
  case dropped(why: String)
}

/// What was typed into a note's editor and no read of the store has given back: the editor shows it over the row's text
/// or the open copy's, which a read that started before the last edit's write may still hold.
struct Typing {
  /// The last edit's text.
  var text: String
  let run: EditRun
  /// The store refused an edit and took none since: the typing stands, with its sentence, until it takes one.
  var isRefused = false
}

/// The editor on the screen, as the model asks for it before it is held or taken away.
@MainActor
protocol ComposingEditor: AnyObject {
  /// Ends an input method's composing: the words it holds so far are the editor's text, and an edit was made of them
  /// (`editTyped`) by the time this returns.
  func finishComposing()
}

/// Leaving a note drops all of it.
struct Selected {
  let id: String
  var locked: LockedState?
  /// Each New Note press over this note is a new number, so an editor already showing it tells a press from the
  /// one before.
  var focus: UInt?
  var showsPreview = false
}

struct UndoOffer: Equatable {
  let note: DeletedNote
  let clearedSelection: Bool
  /// Its timer ends this offer only: a later delete's offer has another.
  let token = UUID()
}

/// A note a change left on the password it was locked with, named while its row holds the blob the change left.
struct LeftNote: Equatable {
  let id: String
  let blob: LockedNote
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
    status: SyncStatus, listFailure: Message?, changeNotFinished: Bool, leftNotesUpdatedAt: [Int],
    isUndoOffered: Bool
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
  let oldBlob: LockedNote
  let newBlob: LockedNote
  let key: LockedNoteKey
}

/// The blob a row held before it was moved to another password, and the key it is sealed under since.
struct MovedBlob {
  let from: LockedNote
  let key: LockedNoteKey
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
  /// Another device had locked the note, and the copy its edits went into is locked. A push may have made another copy,
  /// which is not.
  case copySealed
  /// Another device had locked the note, and nothing was locked of what was typed into it.
  case lockedElsewhere
  /// Nothing is left to lock: the note is gone, or another device locked it and nothing was typed into it here.
  case gone
  case noRecord
  case refused
  case unreachable
  case otherForm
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
  /// By note: the selected one's, and that of a note left while edits of it wait, so a return to it shows them.
  private(set) var typing: [String: Typing] = [:]

  var selectedNote: Note? {
    guard let id = selected?.id else { return nil }
    return notes.first { $0.id == id }
  }

  /// Whether the detail holds the selected note's text, which its editor or the preview shows.
  var showsEditor: Bool {
    guard let note = selectedNote else { return false }
    return openCopies[note.id] != nil || note.text != nil
  }

  /// Opens `id` from `copy`: nothing typed on the copy before is shown over its text, but for a refused edit.
  mutating func show(_ copy: OpenCopy, for id: String) {
    openCopies[id] = copy
    dropTyping(of: id)
  }

  mutating func closeCopy(_ id: String) {
    openCopies[id] = nil
    dropTyping(of: id)
  }

  private mutating func dropTyping(of id: String) {
    guard typing[id]?.isRefused == false else { return }
    typing[id] = nil
  }

  /// The run a key typed into `id` goes on in, nil where it begins one.
  ///
  /// A refused edit of a plain note is shown over the note this session locked and opened since, and what is typed on
  /// there is typed into the open locked note: gone on with, the plain note's run would put it into a plain copy.
  func standingRun(of id: String, for note: EditedNote) -> EditRun? {
    guard let run = typing[id]?.run else { return nil }
    guard note == .openLocked, run.note == .plain, let sealed = sealedHere[id] else { return run }
    let isOnThisLock = openCopies[id].map { $0.blob == sealed } ?? true
    return isOnThisLock ? nil : run
  }

  mutating func type(_ text: String, into id: String, in run: EditRun) {
    typing[id] = Typing(text: text, run: run, isRefused: typing[id]?.isRefused ?? false)
    if seal?.noteID == id { pressedRun = run }
  }

  /// Begins a Lock press on the note of `press`, or its sheet.
  @MainActor
  mutating func press(_ press: Seal) {
    seal = press
    pressedRun = typing[press.noteID]?.run
    // An edit just stored is in the list only once it is read again
    pressedNoteMayHaveAPushsCopy =
      pressedRun?.isStored == true
      || notes.contains { $0.id == press.noteID && $0.isWaiting }
  }

  /// An edit of `id` is in its row: a push can send it before the Lock press on the note ends.
  mutating func noteStoredEdit(of id: String) {
    if seal?.noteID == id { pressedNoteMayHaveAPushsCopy = true }
  }

  /// The store refused the edit that left `text`: the last text typed stands, this one or a later one's.
  mutating func refuseEdit(of id: String, to text: String, in run: EditRun) {
    var refused = typing[id] ?? Typing(text: text, run: run)
    guard refused.run === run else { return }
    refused.isRefused = true
    typing[id] = refused
  }

  mutating func takeEdit(of id: String, in run: EditRun) {
    guard typing[id]?.run === run else { return }
    typing[id]?.isRefused = false
  }

  /// Leaving a note drops the typing of a refused edit, once no edit of it waits. One the store took stays until the
  /// list is read: the row listed still holds the text from before it.
  @MainActor
  mutating func dropRefusedTypingIfLeft(of id: String) {
    guard selected?.id != id, let left = typing[id], left.isRefused, left.run.waiting == 0
    else { return }
    typing[id] = nil
  }

  /// The notes the person deleted on this device, until one is there again: what is typed into a note that is gone and is
  /// not among them, deleted on another device or discarded here as empty, brings it back.
  private(set) var deletedHere: Set<String> = []

  mutating func noteDeletedHere(_ id: String) {
    deletedHere.insert(id)
  }

  /// Takes the list a read gave. It was read after every edit the store took, so each such typing ends, whatever its
  /// row holds: the text typed, or one a sync brought since.
  @MainActor
  mutating func list(_ rows: [Note]) {
    notes = rows
    typing = typing.filter { $0.value.isRefused || $0.value.run.waiting > 0 }
    deletedHere.subtract(rows.map(\.id))
  }

  /// Puts each row a write of this session left, or found locked, in its place in the list, ahead of the read that follows
  /// the write: a locked note is not shown plain until then. One the list holds no longer stays out of it.
  mutating func showWritten(_ rows: [Note]) {
    let written = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    notes = notes.map { written[$0.id] ?? $0 }
  }

  /// The blob this device wrote into each row takes over the row's place in the list and its seal here, and, where the
  /// row was moved to another password, its open copy.
  ///
  /// Only a copy of the blob that was moved: one opened from an earlier blob, whose row a pull wrote since, would seal
  /// its text over the other device's.
  mutating func adopt(_ rows: [Note], moved: [String: MovedBlob] = [:]) {
    showWritten(rows)
    for row in rows {
      guard let blob = row.blob else { continue }
      if let moved = moved[row.id], openCopies[row.id]?.blob == moved.from {
        openCopies[row.id]?.key = moved.key
        openCopies[row.id]?.blob = blob
      }
      if sealedHere[row.id] != nil {
        sealedHere[row.id] = blob
      }
    }
  }

  var sealedHere: [String: LockedNote] = [:]
  var opening: Set<String> = []
  var seal: Seal?
  /// The edits last typed into the note of the last Lock press, up to the press or before it held the editor. Kept here
  /// as their typing ends with a read of the list, which can land before the seal's turn.
  private(set) var pressedRun: EditRun?
  /// Whether a push can have put what was typed into that note into a plain copy, as it found the note locked by another
  /// device: only of a text the note's row holds and the server had not taken as the press began.
  private(set) var pressedNoteMayHaveAPushsCopy = false
  var change = ChangeForm()
  var keptCommit: KeptCommit?
  /// A kept commit's write and settle while they run: a change pressed meanwhile waits for them.
  var commitLanding: Task<Bool, Never>?
  var undoOffer: UndoOffer?
  var storeRefusal: StoreRefusal?
  var status: SyncStatus = .idle
  /// The last edit's wait: an edit after it restarts the wait.
  var syncWait: UUID?
  /// The sync found the key stale: the session stands until what was typed is written, and seals nothing more, as its
  /// password may be stale with the key.
  var isEnding = false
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
  /// The acts asked for that have not ended: no view reads it.
  @ObservationIgnored private(set) var actsLeft = 0
  /// The note of each edit whose write has not ended, in the session's typing or not: one typed as the session had ended,
  /// or into an open copy that a sync closed since, is not. No view reads it.
  @ObservationIgnored private var editsToWrite: [String] = []
  /// The Lock presses that seal a note, until the store's files are rid of its text, each by its own number: no view
  /// reads it. The close of an open note is an act, and is not among them.
  @ObservationIgnored private var lockPresses: [UInt: SealingPress] = [:]
  private var lastLockPress: UInt = 0
  /// The open note's editor, which gives itself as it is made: no view reads it.
  @ObservationIgnored weak var editor: (any ComposingEditor)?
  /// A password change from the moment its record is sent, which the server can have taken from then on, until each locked
  /// note is moved or named: no view reads it.
  @ObservationIgnored private var changeWrite: Task<Void, Never>?
  /// The notes whose open copy has a write of its own in flight.
  private var copyWrites: Set<String> = []

  private let store: LocalStore
  private let sync: Sync
  private let api: any NotesAPI
  private let keychain: MasterKeychain
  private let idiom: Idiom
  private let waits: Waits
  /// The clock, locale and calendar every date the app writes is read by: sync's sentences, the list's rows and the
  /// left-notes sentence name a note by one date, and a conflict copy's line is dated in one zone.
  private let now: @Sendable () -> Int
  private let locale: Locale
  private let calendar: Calendar

  /// Autoupdating by default: a zone or a language changed while the app runs reaches the next date written.
  init(
    api: any NotesAPI, store: LocalStore, keychain: MasterKeychain, idiom: Idiom = Idiom.current,
    now: @escaping @Sendable () -> Int = millisecondsSince1970,
    locale: Locale = .autoupdatingCurrent,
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
    session?.selectedNote
  }

  var searchQuery: String {
    get { session?.search ?? "" }
    set { land(routeGeneration) { $0.search = newValue } }
  }

  var showsPreview: Bool {
    get { session?.selected?.showsPreview ?? false }
    set {
      // The preview takes the editor away, and the words it still composes with it
      editor?.finishComposing()
      land(routeGeneration) { $0.selected?.showsPreview = newValue }
    }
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
      return .copy(text: session.typing[note.id]?.text ?? copy.text)
    }
    if let text = note.text {
      return .plain(text: session.typing[note.id]?.text ?? text)
    }
    return Decisions.lockedDetail(
      selected.locked ?? LockedState(), isSealedHere: isSealedHere(note.id),
      hasPassword: session.password != nil,
      isOpening: session.opening.contains(note.id))
  }

  func rowLines(of note: Note) -> Decisions.RowLines {
    Decisions.rowLines(
      of: note.content, updatedAt: note.updatedAt, now: now(), locale: locale, calendar: calendar)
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
    if session.typing[selected.id]?.isRefused == true {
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
    leftNotes.compactMap { left in
      notes.first { $0.id == left.id && $0.blob == left.blob }?.updatedAt
    }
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
  ///
  /// Where `change` takes the editor of the selected note away (another device's lock or delete, a copy closed), the words
  /// an input method still composes in it are asked for first, and `change` is made again on the session they left.
  /// Any other change leaves the composing alone: asking breaks it off.
  @discardableResult
  private func land(
    _ generation: UInt, password edit: PasswordEdit = .keep,
    _ change: (inout Session) -> Void = { _ in }
  ) -> Bool {
    guard generation == routeGeneration, case .notes(let standing) = route else { return false }
    var session = standing
    session.password = edit.applied(to: session.password)
    change(&session)
    if let editor, standing.showsEditor, !session.showsEditor,
      standing.selected?.id == session.selected?.id
    {
      editor.finishComposing()
      guard case .notes(let withTheWords) = route else {
        fatalError("the words of an editor were typed, and the session they were typed in is gone")
      }
      session = withTheWords
      session.password = edit.applied(to: session.password)
      change(&session)
    }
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
    case .noConnection(let prompt, let sentence):
      enter(.noConnection(prompt, says: sentence))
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
    guard generation == routeGeneration, case .noConnection(let prompt, _) = route else { return }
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
      route = .setup(FormState(failure: Decisions.requestFailure(error, failed: .couldNotSetUp)))
    }
  }

  func unlock(with password: String) async {
    guard case .unlock(let prompt, let keyring, let form) = route, !form.isWorking else { return }
    let generation = routeGeneration
    route = .unlock(prompt, keyring, FormState(isWorking: true))
    do {
      let masterKey = try await runCrypto {
        try NotesCrypto.unwrapKeyring(keyring.blob, password: password)
      }
      guard generation == routeGeneration else { return }
      keychain.save(masterKey)
      await enterNotes(password: password)
      await syncNow()
    } catch {
      logFailure(error)
      guard generation == routeGeneration else { return }
      route = .unlock(
        prompt, keyring, FormState(failure: Decisions.keyringFailure(error, failed: .wrongPassword))
      )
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
    let keyring: KeyringResponse
    switch await readRecord() {
    case .present(let fetched):
      keyring = fetched
    case .missing(let answer):
      return Decisions.keyringCheck(answer)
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
        try NotesCrypto.changePassword(
          ofKeyring: keyring.blob, currentPassword: current, newPassword: new)
      }
    } catch {
      logFailure(error)
      landChange(
        .failed(Decisions.keyringFailure(error, failed: .couldNotChangePassword)), generation)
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
    let write = Task {
      await self.sendChange(updated, over: keyring.version, kept, generation)
      changeWrite = nil
    }
    changeWrite = write
    await write.value
  }

  private func sendChange(
    _ updated: Data, over version: Int, _ kept: KeptCommit, _ generation: UInt
  ) async {
    let put: PutKeyringOutcome
    do {
      put = try await api.putKeyring(baseVersion: version, blob: updated)
    } catch {
      logFailure(error)
      let check = await checkRecord(under: kept.new)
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
    guard landChange(.recordTook(new: kept.new), generation), await commit(kept, generation) else {
      return
    }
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

  /// How many notes a change works on side by side: each takes a derivation or two, a processor core for its whole time.
  private static let notesMovedAtOnce = 4

  /// What `work` makes of each of `ids`, but for the nils, in no set order.
  private func moving<Answer: Sendable>(
    _ ids: [String], _ work: @escaping @MainActor (String) async -> Answer?
  ) async -> [Answer] {
    var answers: [Answer] = []
    var left = ids[...]
    await withTaskGroup(of: Answer?.self) { group in
      for id in left.prefix(Self.notesMovedAtOnce) { group.addTask { await work(id) } }
      left = left.dropFirst(Self.notesMovedAtOnce)
      while let answer = await group.next() {
        if let answer { answers.append(answer) }
        if let id = left.popFirst() { group.addTask { await work(id) } }
      }
    }
    return answers
  }

  /// The locked notes sealed anew under `new`, but for those that do not open under `current`, which the settle looks at.
  private func rewrapLockedNotes(current: String, new: String) async throws -> [RewrappedNote] {
    let rewrapped = await moving(try await store.lockedNoteIDs()) { id in
      await self.caught { try await self.rewrap(id, current: current, new: new) }
    }
    return try rewrapped.compactMap { try $0.get() }
  }

  private func rewrap(_ id: String, current: String, new: String) async throws -> RewrappedNote? {
    guard let blob = try await lockedBlob(of: id) else { return nil }
    let text: String
    if let copy = session?.openCopies[id], copy.blob == blob {
      text = copy.text
    } else {
      do {
        text = try await runCrypto {
          try NotesCrypto.unlockLockedNote(blob, password: current).text
        }
      } catch NotesCrypto.Error.authenticationFailed, NotesCrypto.Error.unsupportedBlobFormat {
        return nil
      }
    }
    let key = try await runCrypto {
      try NotesCrypto.makeLockedNoteKey(password: new, toReseal: blob)
    }
    return RewrappedNote(
      id: id, oldBlob: blob, newBlob: try NotesCrypto.sealLockedNote(text, key: key), key: key)
  }

  /// False only when the session ended before the commit and its settle did. The sync follows the write and the
  /// settle each: the server holds the old blobs under a password its record no longer has.
  private func commit(_ kept: KeptCommit, _ generation: UInt) async -> Bool {
    // Behind the seals that passed their look at the password before the record took the new one: their notes are among
    // the others
    let others = await act { await self.writeCommit(kept, generation) }.value
    guard generation == routeGeneration else { return false }
    guard let others else { return true }
    await readList(generation)
    await setUpDetail(generation)
    scheduleSync(generation)
    let left = await settle(others, kept: kept, generation)
    guard generation == routeGeneration else { return false }
    leftNotes = left
    await readList(generation)
    await setUpDetail(generation)
    scheduleSync(generation)
    return true
  }

  /// The commit's write and its landing: the ids of the locked notes it left as they were, or nil where the store refused
  /// it and the session keeps it, or ended.
  private func writeCommit(_ kept: KeptCommit, _ generation: UInt) async -> [String]? {
    guard generation == routeGeneration else { return nil }
    let written: [Note]
    let others: [String]
    do {
      (written, others) = try await store.rewrapLockedBlobsAnsweringTheOthers(
        kept.notes.map { BlobChange(id: $0.id, expected: $0.oldBlob, blob: $0.newBlob) })
    } catch {
      storeLog.error(
        "commit's rewrapped blobs were refused: \(String(describing: error), privacy: .public)")
      land(generation) { $0.keptCommit = kept }
      return nil
    }
    land(generation) { session in
      session.keptCommit = nil
      session.adopt(
        written,
        moved: Dictionary(
          uniqueKeysWithValues: kept.notes.map { ($0.id, MovedBlob(from: $0.oldBlob, key: $0.key)) }
        ))
      // Ends an earlier attempt's sentence. A note that was locked again stays so: nothing opens it but its Unlock.
      let isRelocked = session.selected?.locked?.isRelocked == true
      session.selected?.locked = isRelocked ? LockedState(isRelocked: true) : nil
    }
    return others
  }

  /// Moves the locked notes that the commit left as they were; the answered ones stay on the password they were locked
  /// with.
  private func settle(_ ids: [String], kept: KeptCommit, _ generation: UInt) async -> [LeftNote] {
    await moving(ids) { id in await self.settle(id, kept: kept, generation) }
  }

  /// Nil where the note is on the new password, or is no locked note any more.
  ///
  /// A note that moves while its key is derived is taken once more, from what its row holds by then.
  private func settle(_ id: String, kept: KeptCommit, _ generation: UInt) async -> LeftNote? {
    var why = "its row moved twice while its key was derived"
    var blob: LockedNote?
    do {
      for _ in 1...2 {
        blob = try await lockedBlob(of: id)
        guard let read = blob, generation == routeGeneration else { return nil }
        let text: String?
        if session?.openCopies[id]?.blob == read {
          text = nil
        } else {
          let current = try await runCrypto { () -> String? in
            do {
              return try NotesCrypto.unlockLockedNote(read, password: kept.current).text
            } catch NotesCrypto.Error.authenticationFailed {
              // Nothing to move where it opens under the new one: locked since a commit the store refused, or elsewhere
              _ = try NotesCrypto.unlockLockedNote(read, password: kept.new)
              return nil
            }
          }
          guard let current else { return nil }
          text = current
        }
        let key = try await runCrypto {
          try NotesCrypto.makeLockedNoteKey(password: kept.new, toReseal: read)
        }
        let isMoved = try await actOrThrow {
          try await self.writeSettled(id, from: read, text: text, under: key, generation)
        }
        if isMoved { return nil }
      }
      blob = try await lockedBlob(of: id)
    } catch {
      why = String(describing: error)
    }
    guard let blob else { return nil }
    storeLog.error(
      "a change left the locked note \(id, privacy: .public) on the password it was locked with: \(why, privacy: .public)"
    )
    return LeftNote(id: id, blob: blob)
  }

  /// The write of one settled note and its landing. `text` is nil for a note that was open: it is sealed from what its
  /// open copy holds by now, after the edits before this turn. False where the row holds another blob by then.
  private func writeSettled(
    _ id: String, from blob: LockedNote, text: String?, under key: LockedNoteKey,
    _ generation: UInt
  ) async throws -> Bool {
    let copy = text == nil ? session?.openCopies[id] : nil
    let held = copy?.blob ?? blob
    guard let text = text ?? copy?.text else { return false }
    guard
      let moved = try await store.rewrapLockedBlobs([
        BlobChange(id: id, expected: held, blob: try NotesCrypto.sealLockedNote(text, key: key))
      ]).first
    else { return false }
    land(generation) { $0.adopt([moved], moved: [id: MovedBlob(from: held, key: key)]) }
    return true
  }

  // MARK: The list, selection, edits

  /// Selects `id` at once. The note left is discarded and the detail read as an act, after the acts before it.
  func select(_ id: String?) {
    guard let session, session.selected?.id != id else { return }
    editor?.finishComposing()
    let generation = routeGeneration
    let left = session.selected?.id
    land(generation) { session in
      session.selected = id.map { Selected(id: $0) }
      if let left { session.dropRefusedTypingIfLeft(of: left) }
      if case .refused(let refused, _) = session.seal, refused == left {
        session.seal = nil
      }
    }
    act {
      // A note selected again by now is in the editor, and takes keys
      if let left, self.selectedNoteID != left, await self.discard(left, generation) {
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
      "the store refused the \(String(describing: attempt), privacy: .public): \(String(describing: error), privacy: .public)"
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
  /// for each reaches it in no set order (two started one after the other were seen reversed). Every act is run: a
  /// session ends only once no act is left (`loseSession`), and an edit typed into a plain note after that is written all
  /// the same.
  @discardableResult
  func act<Answer: Sendable>(_ act: @escaping @MainActor () async -> Answer) -> Task<Answer, Never>
  {
    let before = lastAct
    let asked = Task {
      await before?.value
      return await act()
    }
    actsLeft += 1
    lastAct = Task {
      _ = await asked.value
      actsLeft -= 1
    }
    return asked
  }

  /// Runs an act that can fail, and returns once it ended.
  private func actOrThrow<Answer: Sendable>(
    _ act: @escaping @MainActor () async throws -> Answer
  ) async throws -> Answer {
    try await self.act { await self.caught(act) }.value.get()
  }

  private func caught<Answer: Sendable>(_ work: @MainActor () async throws -> Answer) async
    -> Result<Answer, any Error>
  {
    do {
      return .success(try await work())
    } catch {
      return .failure(error)
    }
  }

  /// Returns once no act is left: one asked for while this waited is waited for too.
  func settled() async {
    while actsLeft > 0 {
      await lastAct?.value
    }
  }

  /// Ends an input method's composing and begins the wait a quit needs before the program ends, which gives up after
  /// `waits.quit`; nil when nothing is left to write.
  func finishWritingBeforeQuit() -> Task<Void, Never>? {
    editor?.finishComposing()
    guard isWriting else { return nil }
    let (ends, end) = AsyncStream.makeStream(of: Bool.self)
    func waitForTheWrites() {
      Task {
        while isWriting {
          await settled()
          await lockPresses.values.first?.task.value
          await waitForTheChange()
        }
        end.yield(true)
      }
    }
    waitForTheWrites()
    Task {
      try? await Task.sleep(for: waits.quit)
      end.yield(false)
    }
    return Task {
      for await isInTime in ends {
        guard isInTime else { return logUnwrittenAtQuit() }
        // Words begun while this waited
        editor?.finishComposing()
        guard isWriting else { return }
        waitForTheWrites()
      }
    }
  }

  /// Whether something the person did is still to be written: an act, the seal of a Lock press, which is no act until
  /// the record is read and the key derived, or a password change that the server may have taken.
  private var isWriting: Bool {
    actsLeft > 0 || !lockPresses.isEmpty || isMovingNotes
  }

  /// Ended before each locked note is moved or named, the change would leave notes on the old password with no word of it.
  private var isMovingNotes: Bool {
    changeWrite != nil || session?.commitLanding != nil
  }

  private func waitForTheChange() async {
    await changeWrite?.value
    _ = await session?.commitLanding?.value
  }

  private func logUnwrittenAtQuit() {
    let unwritten = Set(editsToWrite).sorted()
    let unlocked = lockPresses.values.filter { !$0.hasEnded }.map(\.noteID).sorted()
    storeLog.error(
      "the app quits over what did not end in time: acts left: \(self.actsLeft, privacy: .public); the notes whose typing was not written: \(unwritten.isEmpty ? "none" : unwritten.joined(separator: " "), privacy: .public); the notes whose lock was not written: \(unlocked.isEmpty ? "none" : unlocked.joined(separator: " "), privacy: .public); a password change was still moving the locked notes: \(self.isMovingNotes, privacy: .public)"
    )
  }

  /// An edit typed: shown at once over the row's text or the open copy's, and written as an act.
  ///
  /// `shown` is the text the editor held before the edit, which the list may have left behind already: a read lands in
  /// the model before the editor shows it.
  func editTyped(id: String, in note: EditedNote, from shown: String, to text: String) {
    // A key can reach the editor of a session that has just ended, before the next update takes its view away. A plain
    // note takes it still, by the act below, but for one deleted by then.
    if session == nil, note == .openLocked {
      logUnwrittenEdit(
        of: id, "the session the locked note was open in had ended, and its key with it")
      return
    }
    let run = session?.standingRun(of: id, for: note) ?? EditRun(in: note, typedOver: shown)
    run.begin()
    land(routeGeneration) { $0.type(text, into: id, in: run) }
    editsToWrite.append(id)
    act { await self.saveEdit(id: id, to: text, in: run) }
  }

  private func saveEdit(id: String, to text: String, in run: EditRun) async {
    let generation = routeGeneration
    let end: EditEnd
    do {
      defer { endEditToWrite(of: id) }
      end = try await write(id: id, to: text, in: run, generation)
    } catch {
      logUnwrittenEdit(of: id, "the store refused it: \(error)")
      run.endUnwritten()
      land(generation) { session in
        session.refuseEdit(of: id, to: text, in: run)
        session.dropRefusedTypingIfLeft(of: id)
      }
      return
    }
    switch end {
    case .stored:
      run.end(storing: text)
      land(generation) { session in
        session.takeEdit(of: id, in: run)
        session.noteStoredEdit(of: id)
      }
    case .kept(let copy):
      run.end(keptIn: copy)
      land(generation) { $0.takeEdit(of: id, in: run) }
    case .dropped(let why):
      logUnwrittenEdit(of: id, why)
      run.endUnwritten()
    }
    land(generation) { $0.dropRefusedTypingIfLeft(of: id) }
    await readList(generation)
    await setUpDetail(generation)
    if case .dropped = end { return }
    scheduleSync(generation)
  }

  private func endEditToWrite(of id: String) {
    guard let written = editsToWrite.firstIndex(of: id) else {
      fatalError("the write of an edit of note \(id) ended that was never asked for")
    }
    editsToWrite.remove(at: written)
  }

  /// Says why nothing holds what was typed into `id`: never the text.
  private func logUnwrittenEdit(of id: String, _ why: String) {
    storeLog.error(
      "an edit of note \(id, privacy: .public) was not written: \(why, privacy: .public)")
  }

  private func write(id: String, to text: String, in run: EditRun, _ generation: UInt)
    async throws -> EditEnd
  {
    if run.note == .openLocked, session?.openCopies[id] != nil {
      return try await writeOpenCopy(id: id, to: text, generation)
    }
    let lost: LostRow =
      switch run.note {
      case .plain:
        .keepsTheEdit(in: run.copy, bringsBack: session?.deletedHere.contains(id) == false)
      case .openLocked:
        // No copy in the clear of what was typed into a locked note. A row that is plain again by now takes it all the
        // same (PLAN.md, Editing)
        .dropsTheEdit
      }
    let answer = try await store.writeEdit(
      id: id, text: text, typedOver: run.held, ifRowIsLost: lost, now: now(),
      timeZone: calendar.timeZone)
    switch answer {
    case .written, .broughtBack:
      return .stored
    case .keptInCopy(let copy):
      return .kept(in: copy)
    case .notWritten(let reason) where text.isEmpty && run.note == .plain:
      let found = reason == .locked ? "locked" : "deleted"
      return .dropped(why: "it left no text, and the note was \(found) by then")
    case .notWritten(.locked):
      return .dropped(
        why: "the open locked note was closed before the edit's turn, and no plain note takes it")
    case .notWritten(.deleted), .notWritten(.gone):
      return .dropped(why: "the note was deleted")
    }
  }

  /// Seals `text` into the row of an open locked note; a row that holds another blob than the copy's drops it.
  private func writeOpenCopy(id: String, to text: String, _ generation: UInt) async throws
    -> EditEnd
  {
    // A change's commit gives an open copy its new blob: one that came while this write waited is written
    // against once more.
    copyWrites.insert(id)
    defer { copyWrites.remove(id) }
    for _ in 1...2 {
      guard let copy = session?.openCopies[id] else { break }
      let blob = try NotesCrypto.sealLockedNote(text, key: copy.key)
      if let written = try await store.replaceLockedBlobs(
        [BlobChange(id: id, expected: copy.blob, blob: blob)], now: now()
      ).first {
        // The copy was closed or given another blob meanwhile (a sync's end, a change's commit): the row keeps what
        // was written.
        land(generation) { session in
          guard session.openCopies[id]?.blob == copy.blob else { return }
          session.openCopies[id] = OpenCopy(key: copy.key, text: text, blob: blob)
          session.adopt([written])
        }
        return .stored
      }
      if session?.openCopies[id]?.blob == copy.blob { break }
    }
    guard session?.openCopies[id] != nil else {
      return .dropped(why: "the open locked note was closed as the edit was written")
    }
    land(generation) { $0.closeCopy(id) }
    return .dropped(why: await whatTheRowOfAnOpenNoteIs(id))
  }

  /// What is found of the row of an open locked note that did not take the note's edit.
  private func whatTheRowOfAnOpenNoteIs(_ id: String) async -> String {
    do {
      guard let row = try await store.note(id: id) else { return "the note was deleted" }
      return row.isLocked
        ? "its row holds another blob than the note was opened from" : "its row is plain"
    } catch {
      return "its row does not hold the blob the note was opened from, and was not read: \(error)"
    }
  }

  // MARK: Lock

  /// What was typed before the press is in the note once it is locked: the words an input method still composes are
  /// asked for first, and the close of an open note, as the write of a seal, is an act, after the edits before it.
  func pressLock() {
    guard let note = selectedNote, isLockNoteEnabled else { return }
    editor?.finishComposing()
    let generation = routeGeneration
    switch Decisions.lockRoute(noteIsOpen: isOpen(note.id), verifiedPassword: session?.password) {
    case .relock:
      land(generation) { $0.press(.pressing(noteID: note.id)) }
      act { self.closeOpenNote(note.id, generation) }
    case .sheet:
      land(generation) { $0.press(.sheet(LockSheet(noteID: note.id))) }
    case .sealWithVerified(let password):
      land(generation) { $0.press(.pressing(noteID: note.id)) }
      startSeal(of: note.id, with: .session(password), generation)
    }
  }

  @discardableResult
  private func startSeal(of id: String, with password: KeyPassword, _ generation: UInt)
    -> Task<Void, Never>
  {
    lastLockPress &+= 1
    let number = lastLockPress
    let task = Task {
      let isSealed = await runSeal(of: id, with: password, generation)
      lockPresses[number]?.hasEnded = true
      // Once the lock has landed, as this can wait for a read
      if isSealed { await store.clearRemovedTexts() }
      lockPresses[number] = nil
    }
    lockPresses[number] = SealingPress(noteID: id, task: task)
    return task
  }

  /// Ends the composing of the words an input method began in `id` after a press, before the editor was held: an edit is
  /// made of them, which waits behind the press's act.
  private func finishComposing(in id: String) {
    if session?.selected?.id == id { editor?.finishComposing() }
  }

  private func hasWaitingEdit(of id: String) -> Bool {
    guard let run = session?.typing[id]?.run else { return false }
    return run.waiting > 0
  }

  /// The close goes behind an edit that waits. The editor is held by its next update after the press, so this ends.
  private func closeOpenNote(_ id: String, _ generation: UInt) {
    finishComposing(in: id)
    if hasWaitingEdit(of: id) {
      act { self.closeOpenNote(id, generation) }
      return
    }
    land(generation) { session in
      session.seal = nil
      session.closeCopy(id)
      if session.selected?.id == id {
        session.selected?.locked = LockedState(isRelocked: true)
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
    guard case .sheet(let sheet) = session?.seal, sheet.noteID == noteID, !sheet.isWorking else {
      return
    }
    let generation = routeGeneration
    land(generation) { $0.seal = .sheet(LockSheet(noteID: noteID, isWorking: true)) }
    await startSeal(of: noteID, with: .typed(password), generation).value
  }

  /// True when a note was sealed.
  private func runSeal(of id: String, with password: KeyPassword, _ generation: UInt) async
    -> Bool
  {
    let keyring: KeyringResponse
    switch await readRecord() {
    case .present(let fetched):
      keyring = fetched
    case .missing(let answer):
      await landSeal(Decisions.sealEnd(answer), of: id, with: password, generation)
      return false
    }
    do {
      _ = try await runCrypto {
        try NotesCrypto.unwrapKeyring(keyring.blob, password: password.text)
      }
    } catch {
      logFailure(error)
      await landSeal(
        Decisions.sealEnd(verificationFailed: error), of: id, with: password, generation)
      return false
    }
    switch await seal(id, pressedOn: id, with: password, generation) {
    case .sealed:
      return true
    case .typedInto(let copy, let locked):
      if case .sealed = await seal(
        copy.id, pressedOn: id, lockedElsewhere: locked, with: password, generation)
      {
        return true
      }
      return false
    case .ended:
      return false
    }
  }

  /// Seals `id` for the Lock press on `pressed`: that note itself, or the copy its typing went into, with the row the
  /// other device locked in `lockedElsewhere`.
  private func seal(
    _ id: String, pressedOn pressed: String, lockedElsewhere: Note? = nil,
    with password: KeyPassword, _ generation: UInt
  ) async -> SealTurn {
    let key: LockedNoteKey
    do {
      key = try await runCrypto {
        try NotesCrypto.makeLockedNoteKey(password: password.text)
      }
    } catch {
      logFailure(error)
      await landSeal(
        .failed, foundLocked: [lockedElsewhere], of: pressed, with: password, generation)
      return .ended
    }
    guard generation == routeGeneration else { return .ended }
    while true {
      // An act of its own, asked for only now: the acts after the press do not wait for the server and the derivations
      let turn = await act {
        await self.writeSeal(
          of: id, pressedOn: pressed, lockedElsewhere: lockedElsewhere, under: key, with: password,
          generation)
      }
      .value
      // Asked for again behind an edit that waits. The editor is held by its next update after the press, so this ends
      if let turn { return turn }
    }
  }

  /// Nil, with nothing written, where an edit typed before the editor was held waits behind this turn.
  private func writeSeal(
    of id: String, pressedOn pressed: String, lockedElsewhere: Note?, under key: LockedNoteKey,
    with password: KeyPassword, _ generation: UInt
  ) async -> SealTurn? {
    guard let session, !session.isEnding else { return .ended }
    finishComposing(in: id)
    if hasWaitingEdit(of: id) { return nil }
    guard Decisions.sealsUnder(password, held: session.password) else {
      let why =
        switch password {
        case .session: "the session no longer holds the password it was pressed with"
        case .typed: "the session holds another password than the one typed"
        }
      sessionLog.error(
        "the lock of note \(id, privacy: .public) ended before its seal: \(why, privacy: .public)")
      await landSeal(
        .failed, foundLocked: [lockedElsewhere], of: pressed, with: password, generation)
      return .ended
    }
    do {
      let answer = try await store.sealPlainNote(id: id, now: now()) { text in
        try NotesCrypto.sealLockedNote(text, key: key)
      }
      switch answer {
      case .sealed(let row):
        await landSeal(
          .sealed, sealed: row, foundLocked: [lockedElsewhere], of: pressed, with: password,
          generation)
        return .sealed
      case .notPlain(let locked):
        if id == pressed, let copy = self.session?.pressedRun?.copy {
          return .typedInto(copy, beside: locked)
        }
        await landSeal(
          .gone, foundLocked: [lockedElsewhere, locked], of: pressed, with: password, generation)
        return .ended
      }
    } catch {
      logFailure(error)
      await landSeal(
        .failed, foundLocked: [lockedElsewhere], of: pressed, with: password, generation)
      return .ended
    }
  }

  /// `id` is the note of the press, `sealed` the row its seal left, that note's or its copy's, and `foundLocked` the rows
  /// that another device had locked.
  ///
  /// The press ends in the landing that shows its note locked, by this device or another: an editor given back over the
  /// note's plain text takes keys, and a read of the list after the seal can be refused or superseded.
  private func landSeal(
    _ found: SealEnd, sealed: Note? = nil, foundLocked: [Note?] = [], of id: String,
    with password: KeyPassword, _ generation: UInt
  ) async {
    guard generation == routeGeneration, let pressed = session else { return }
    let isLockedElsewhere =
      foundLocked.contains { $0 != nil } || pressed.notes.contains { $0.id == id && $0.isLocked }
    let end =
      isLockedElsewhere
      ? Decisions.sealEndOverAnotherDevicesLock(
        found, password: password, isTypedInto: pressed.pressedRun != nil,
        mayHaveAPushsCopy: pressed.pressedNoteMayHaveAPushsCopy)
      : found
    let outcome = Decisions.sealOutcome(
      end, of: id, password: password, selectedID: selectedNoteID)
    if end == .copySealed || end == .lockedElsewhere {
      storeLog.error(
        "a Lock press on note \(id, privacy: .public) found it locked by another device: what was typed into it here may be in a conflicted copy that is not locked"
      )
    }
    guard
      land(
        generation, password: outcome.password,
        { session in
          session.showWritten(foundLocked.compactMap(\.self))
          if let sealed {
            session.showWritten([sealed])
            session.sealedHere[sealed.id] = sealed.blob
            if session.selected?.id == sealed.id { session.selected?.locked = LockedState() }
          }
          session.seal = outcome.seal
        })
    else { return }
    // Issued in the same turn: a read issued before the seal was written, which holds the plain row, lands nothing
    await readList(generation)
    await setUpDetail(generation)
    trigger(outcome.sync, generation)
  }

  // MARK: Open a locked note

  private func setUpDetail(_ generation: UInt) async {
    guard generation == routeGeneration, let session, let selected = session.selected,
      let note = selectedNote
    else { return }
    let setup = Decisions.detailSetup(
      isLocked: note.isLocked, hasCopy: isOpen(note.id), standing: selected.locked,
      isSealedHere: isSealedHere(note.id), hasPassword: session.password != nil,
      isOpening: session.opening.contains(note.id))
    land(generation) { $0.selected?.locked = setup.state }
    // A note whose Lock press waits for its turn is not opened under it: an edit before it can find the row moved
    guard setup.startsOpen, session.seal != .pressing(noteID: note.id),
      let password = session.password,
      let blob = await beginOpen(note.id, generation)
    else { return }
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
    guard let password = session?.password, let blob = await beginOpen(id, generation) else {
      return
    }
    await finishOpen(id, from: blob, with: .session(password), generation)
  }

  /// The blob an open derives from, or nil when no open begins: one open per note, for the selected note's
  /// locked state alone.
  private func beginOpen(_ id: String, _ generation: UInt) async -> LockedNote? {
    guard let session, session.selected?.id == id, session.selected?.locked != nil,
      !session.opening.contains(id)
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
  private func finishOpen(
    _ id: String, from first: LockedNote, with password: KeyPassword, _ generation: UInt
  ) async {
    var blob = first
    var end = OpenEnd.moved
    for attempt in 1...2 {
      let opened: (text: String, key: LockedNoteKey)
      do {
        let deriving = blob
        opened = try await runCrypto {
          try NotesCrypto.unlockLockedNote(deriving, password: password.text)
        }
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
      let stored: LockedNote?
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
        guard attempt == 1 else { break }
        continue
      }
      let copy = OpenCopy(key: opened.key, text: opened.text, blob: blob)
      if case .typed(let typed) = password, let held = session?.password, held != typed {
        guard let moved = await moveToSessionsPassword(id, copy, under: held, generation) else {
          return
        }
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
  private func refusal(_ refusedBy: OpenEnd, of password: KeyPassword, _ generation: UInt) async
    -> OpenEnd?
  {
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
    land(generation, password: Decisions.passwordAfterCheck(check, of: .session(password))) {
      session in
      if session.selected?.id == id, session.selected?.locked?.failure == .lockedWithAnotherPassword
      {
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
  ///
  /// How the open ends, or nil once its end has landed: the session's, or the note's opening on its new blob.
  private func moveToSessionsPassword(
    _ id: String, _ copy: OpenCopy, under current: String, _ generation: UInt
  ) async -> OpenEnd? {
    let keyring = await checkRecord(under: current)
    guard land(generation, password: Decisions.passwordAfterCheck(keyring, of: .session(current)))
    else { return nil }
    if keyring == .opens, session?.password == current {
      do {
        let key = try await runCrypto {
          try NotesCrypto.makeLockedNoteKey(password: current, toReseal: copy.blob)
        }
        guard generation == routeGeneration else { return nil }
        let sealed = try NotesCrypto.sealLockedNote(copy.text, key: key)
        let open = OpenCopy(key: key, text: copy.text, blob: sealed)
        let isMoved = try await actOrThrow {
          try await self.writeMove(of: id, from: copy.blob, to: open, generation)
        }
        guard isMoved else { return .moved }
        // Before the reads: the note is open from here on, and can be locked again as they run
        landOpen(.opened, of: id, generation)
        await readList(generation)
        await setUpDetail(generation)
        scheduleSync(generation)
        return nil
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

  /// The write of a note moved to the session's password and its landing. False where the row holds another blob by then.
  private func writeMove(
    of id: String, from blob: LockedNote, to open: OpenCopy, _ generation: UInt
  ) async throws -> Bool {
    guard
      let moved = try await store.rewrapLockedBlobs(
        [BlobChange(id: id, expected: blob, blob: open.blob)]
      ).first
    else { return false }
    land(generation) { session in
      session.show(open, for: id)
      session.adopt([moved])
    }
    return true
  }

  private func lockedBlob(of id: String) async throws -> LockedNote? {
    guard let row = try await store.note(id: id), row.isLocked else { return nil }
    return row.blob
  }

  private func landOpen(_ end: OpenEnd, of id: String, _ generation: UInt) {
    if end != .opened {
      sessionLog.log(
        "the open of note \(id, privacy: .public) ended \(String(describing: end), privacy: .public)"
      )
    }
    let selectedHere = session?.selected?.id == id
    let outcome = Decisions.openOutcome(
      end, standing: selectedHere ? session?.selected?.locked : nil)
    land(generation, password: outcome.password) { session in
      session.opening.remove(id)
      if selectedHere { session.selected?.locked = outcome.locked }
    }
  }

  // MARK: Delete and undo

  /// Deletes `row` as an act, after the edits before it: the words its editor still composes are asked for first, so an
  /// undo of the delete brings them back with the rest.
  func pressDelete(_ row: Note) {
    if selectedNoteID == row.id { editor?.finishComposing() }
    act { await self.delete(row) }
  }

  func delete(_ row: Note) async {
    guard let session else { return }
    let generation = routeGeneration
    let neighbor =
      idiom == .mac
      ? Decisions.selectionAfterDelete(
        deletedID: row.id, in: visibleNotes.map(\.id), selectedID: session.selected?.id)
      : nil
    let deleted: DeletedNote?
    do {
      deleted = try await store.deleteNote(id: row.id, now: now())
    } catch {
      recordRefusal(.delete, error, generation)
      return
    }
    // Before the list is read, which takes a note that is there out again
    land(generation) { $0.noteDeletedHere(row.id) }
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
      try await store.restore(offer.note, timeZone: calendar.timeZone)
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
      return await loseSession(generation)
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
      await self?.syncWaitEnded(token)
    }
  }

  /// Syncs where `token` is the wait of the last edit still: a session that began since holds none of an earlier one's.
  func syncWaitEnded(_ token: UUID) async {
    guard session?.syncWait == token else { return }
    await syncNow()
  }

  /// The acts asked for until now end first, in the session they were asked for in: no other place leaves its screen.
  private func loseSession(_ generation: UInt) async {
    sessionLog.log("the session ends once its acts did: the sync answered needsUnlock")
    land(generation) { $0.isEnding = true }
    editor?.finishComposing()
    while actsLeft > 0 || isMovingNotes {
      await waitForTheChange()
      await settled()
      // Words begun while this waited
      editor?.finishComposing()
    }
    // The session stood meanwhile, and another sync may have ended it
    guard generation == routeGeneration else { return }
    keychain.delete()
    enter(.ending)
    let generation = routeGeneration
    let answer = await readRecord()
    guard generation == routeGeneration else { return }
    await go(Decisions.route(after: answer, prompt: .changedElsewhere))
  }

  // MARK: Reads

  private func readList(_ generation: UInt) async {
    guard generation == routeGeneration else { return }
    lastListRead &+= 1
    let read = lastListRead
    do {
      let rows = try await store.notes()
      // Superseded by a read issued after it in the same session, which lands a list at least as new.
      guard read == lastListRead else { return }
      land(generation) { session in
        session.list(rows)
      }
    } catch {
      recordRefusal(.read, error, generation)
      return
    }
    endRefusal(of: .read, generation)
  }

  /// A derivation is slow enough to be felt on the main actor, so it runs off it.
  private nonisolated func runCrypto<T: Sendable>(
    _ work: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await Task.detached(priority: .userInitiated, operation: work).value
  }
}
