import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesLog
import NotesSync
import Observation

private let storeLog = Log(.store)
private let sessionLog = Log(.session)

/// The failure a catch turns into a sentence or a silent end.
private func logFailure(_ error: any Error, in function: StaticString = #function) {
  sessionLog.error(
    "\(function) failed: \(error)")
}

enum Message: Equatable, Sendable {
  case noConnection
  case noConnectionScreen
  /// Sync says it of a sync (SyncMessages.otherForm).
  case otherForm
  case wrongPassword
  case couldNotSetUp
  case couldNotChangePassword
  /// How a change ended whose form was gone by then.
  case passwordChanged
  indirect case changeDidNotFinish(because: Message)
  case couldNotLock
  /// Another device's lock is in the note, and the copy of what was typed into it here could not be locked.
  case lockedElsewhereFirst
  case couldNotUnlock
  case noConnectionToLock
  /// Sync says the same sentence (SyncMessages.keyringUnusable).
  case keyringUnusable
  case changedElsewhere
  case lockedWithAnotherPassword
  case changeNotFinished
  case changedLeftNotes(LeftNotes, now: Int, locale: Locale, calendar: Calendar)
  /// Sync says the same sentence (SyncMessages.keychainUnreadable).
  case unlockKeychainUnreadable
  case unlockNoteUnreadable
  case unlockFirstDevicePrompt
  case unlockPasswordPrompt
  case couldNotEdit
  case couldNotCreate
  case couldNotDelete
  case changedBeforeDelete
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
  case serverWithoutTheNotes
  case useThisServer
  case useThisServerTitle
  case useServerWithNoPassword
  case useServerWithAnotherPassword
  case serversPasswordPrompt
  case couldNotUseThisServer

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
    case .passwordChanged:
      return "Notes changed the password."
    case .changeDidNotFinish(.couldNotChangePassword):
      return Message.couldNotChangePassword.text
    case .changeDidNotFinish(.serverWithoutTheNotes):
      // The server's own line says why, as long as it is so
      return "The password change didn't finish."
    case .changeDidNotFinish(because: let why):
      return "The password change didn't finish. " + why.text
    case .couldNotLock:
      return "Notes couldn't lock the note. Try again."
    case .lockedElsewhereFirst:
      return "Another device locked this note first. "
        + "What you typed here is in a conflicted copy that isn't locked. "
        + "To lock it, open the copy and press Lock."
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
    case .changedLeftNotes(let left, let now, let locale, let calendar):
      return Self.changedLeftNotes(left, now: now, locale: locale, calendar: calendar)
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
    case .changedBeforeDelete:
      return "This note was changed on another device. To delete it anyway, delete it again."
    case .couldNotUndo:
      return "Notes couldn't undo the delete. Try again."
    case .couldNotRead:
      return "Notes couldn't load your notes. Notes will try again."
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
    case .serverWithoutTheNotes:
      return "This server doesn't have your notes. Check that it opened the right database. "
        + "The notes on this device are safe, and Notes will keep trying."
    case .useThisServer:
      return "Use This Server…"
    case .useThisServerTitle:
      return "Use This Server?"
    case .useServerWithNoPassword:
      return
        "You'll create a new password, and the notes on this device will be sent to this server. "
        + "Notes that are only on your other server won't be."
    case .useServerWithAnotherPassword:
      return
        "You'll enter this server's password, and the notes on this device will be added to the notes there. "
        + "Notes that are only on your other server won't be."
    case .serversPasswordPrompt:
      return "Enter this server's password."
    case .couldNotUseThisServer:
      return "Notes couldn't use this server. Try again."
    }
  }

  var clearsTypedPassword: Bool {
    self == .wrongPassword || self == .lockedWithAnotherPassword
  }

  private static func changedLeftNotes(
    _ left: LeftNotes, now: Int, locale: Locale, calendar: Calendar
  ) -> String {
    func dates(_ times: [Int]) -> String {
      times.sorted().map {
        Note.relativeDate(of: $0, now: now, locale: locale, calendar: calendar)
      }.joined(separator: ", ")
    }
    var sentences = ["Notes changed the password."]
    let (known, later) = (dates(left.ofAKnownForm), dates(left.ofALaterForm))
    switch left.ofAKnownForm.count {
    case 0: break
    case 1:
      sentences.append(
        "One locked note still has the password it was locked with: the one last edited \(known). "
          + "To move it to the new password, open it with that password.")
    case let count:
      sentences.append(
        "\(count) locked notes still have the password they were locked with: the ones last edited \(known). "
          + "To move them to the new password, open each with that password.")
    }
    switch left.ofALaterForm.count {
    case 0: break
    case 1:
      sentences.append(
        "One locked note was locked by a newer version of Notes and still has the password it was locked with: "
          + "the one last edited \(later). Update Notes on this device to open it.")
    case let count:
      sentences.append(
        "\(count) locked notes were locked by a newer version of Notes and still have the password they were "
          + "locked with: the ones last edited \(later). Update Notes on this device to open them.")
    }
    return sentences.joined(separator: " ")
  }
}

/// The lengths of the waits the model keeps. Each is run by the model's `RunAfter` but `launchFloor`, which `start()` sleeps
/// by the system's clock.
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

/// Runs `work` once `wait` is over. The model's is given at its making: `runAfterBySystemClock` in the app, and in a unit
/// test one whose waits end when the test says so.
typealias RunAfter =
  @MainActor (
    _ wait: Duration, _ work: @escaping @MainActor () async -> Void
  ) -> Void

/// Asks the system for time to go on while the app is out of sight. The answer gives the time back; `isUp` is called where
/// the system takes it first, and gives it back too.
typealias AskForTime = @MainActor (_ isUp: @escaping @MainActor () -> Void) -> @MainActor () -> Void

/// The time gone by since some moment that stays the same as long as the app runs, by which the model says how long it
/// waited. The model's is given at its making: `timeGoneByOnTheSystemClock` in the app, and in a unit test one that stands
/// where the test puts it.
typealias TimeGoneBy = @MainActor () -> Duration

/// A clock that goes on while the machine sleeps and that nobody sets, as the one of `Date` is set.
let timeGoneByOnTheSystemClock: TimeGoneBy = {
  let start = ContinuousClock.now
  return { ContinuousClock.now - start }
}()

@MainActor
func runAfterBySystemClock(_ wait: Duration, _ work: @escaping @MainActor () async -> Void) {
  Task {
    try? await Task.sleep(for: wait)
    await work()
  }
}

/// The screen, each with the state only it has: leaving a screen drops its state with it.
enum Route {
  case launching
  /// The server gave no answer that says whether there is a password; `says` is the sentence on the screen.
  case noConnection(UnlockPrompt, says: Message)
  case setup(FormState)
  case unlock(UnlockPrompt, KeyringResponse, FormState)
  case notes(Session)
  /// The session ended with its key: the notes screen stands empty until a read of the record names the next one.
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
}

struct FormState: Equatable {
  var isWorking = false
  var failure: Message?
}

/// What "Use This Server…" has over the notes. The session stands under it, with its key and its notes, until the new key
/// takes the old one's place.
enum ServerSwitch: Equatable {
  case asking(OtherServer)
  case newPassword(FormState)
  case serversPassword(FormState)

  var form: FormState? {
    switch self {
    case .asking: nil
    case .newPassword(let form), .serversPassword(let form): form
    }
  }

  /// The form, where one stands, as `form`.
  func with(_ form: FormState) -> ServerSwitch {
    switch self {
    case .asking: self
    case .newPassword: .newPassword(form)
    case .serversPassword: .serversPassword(form)
    }
  }
}

/// The locked notes that a password change left on the password they were locked with, by their edit times.
struct LeftNotes: Equatable {
  /// A password opens these, and moves them.
  var ofAKnownForm: [Int] = []
  /// No password opens these before the app is a newer one.
  var ofALaterForm: [Int] = []

  var isEmpty: Bool { ofAKnownForm.isEmpty && ofALaterForm.isEmpty }
}

/// A locked note that is open in the session.
struct OpenCopy: NotShown {
  /// The blob the copy was opened from or last written to, and its key.
  var lock: OpenLock
  var text: String
  /// What is typed into the editor that was given this copy.
  var run: EditRun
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
  let isWorking: Bool
  var failure: Message?
  /// Its last try failed, though a sync has ended the sentence that said so.
  let hasFailed: Bool
  var id: String { noteID }

  init(noteID: String, isWorking: Bool = false, failure: Message? = nil) {
    (self.noteID, self.isWorking, self.failure) = (noteID, isWorking, failure)
    hasFailed = failure != nil
  }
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
enum Detail: Equatable, NotShown {
  case plain(text: String)
  case copy(text: String)
  /// The "Locked Note" look with Unlock: a note this session sealed, or locked again from its copy, or one that a Lock
  /// press found locked by another device.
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

/// What an editor holds, which says how a key typed into it is stored: whatever became of the note's row by then, what was
/// typed into an open locked note is stored in no plain one.
enum EditedNote {
  case plain
  /// The run began as the editor was given the open copy, and its key is there though the copy was closed since.
  case openLocked(EditRun)
}

/// The edits typed one after another into one note, each over the one before. A run of a plain note begins with the first
/// edit, typed over the text the store gave the editor; one of a locked note as the editor is given its open copy. It
/// lasts until the editor is given another text: an edit whose act runs once the note was left still belongs to its run,
/// and a return to the note while one waits goes on in it, in another editor.
@MainActor
final class EditRun {
  /// What the store last held of the note as the editor knew it: the content the first edit was typed over, then what each
  /// write of this device's left. An edit the store refused is not in it, so the next one is written over what stood
  /// before.
  private(set) var held: Content
  /// The key that the text of a locked note is sealed under, which a run once given one never loses: from the open copy
  /// that it began in, from one that it goes on over, as the editor shows a refused edit of a plain note over the note that
  /// another device locked and the session opened, or from this device's Lock (`isSealedHere`).
  private(set) var key: LockedNoteKey?
  /// Whether this device's Lock sealed the plain note that the run was typed into: what is typed in it from then on goes
  /// into that locked note, though the editor was given a plain one.
  private(set) var isSealedHere = false
  /// The edits whose write has not ended.
  private(set) var waiting = 0

  init(over shown: String) {
    held = .text(shown)
  }

  init(over lock: OpenLock) {
    held = .locked(lock.blob)
    key = lock.key
  }

  /// Whatever the store holds of it by now: what was typed on in a conflict copy is held as its text (`held`).
  var isOfALockedNote: Bool { key != nil }

  func begin() {
    waiting += 1
  }

  /// Ends the write of one edit: the store holds `content` for it, in the note's row or in the conflict copy of the typing.
  func end(storing content: Content, under key: LockedNoteKey? = nil) {
    waiting -= 1
    held = content
    if let key { self.key = key }
  }

  /// Ends the write of one edit that left nothing in the store: it was refused or dropped.
  func endUnwritten() {
    waiting -= 1
  }

  /// The editor goes on with this run's text over `copy`.
  func goOn(over copy: OpenLock) {
    if key == nil { key = copy.key }
  }

  /// This device sealed what the note held, a text or a blob under another password. What was typed over another content
  /// than that is still typed over it, and is sealed under the new password all the same.
  func move(from content: Content, to lock: OpenLock) {
    if case .text = content { isSealedHere = true }
    if held == content {
      (held, key) = (.locked(lock.blob), lock.key)
    } else if key != nil || isSealedHere {
      key = lock.key
    }
  }
}

/// A delete that waits for its turn.
struct PressedDelete {
  let token = UUID()
  let noteID: String
  /// What the screen showed of the note as it was pressed, then what each write of this device's since left of that: any
  /// other content that the note holds at the turn is another device's.
  var shown: Shown
  /// The session's password as it was pressed, which another device's lock of the text shown opens with.
  let password: Password?
  /// Nil until the first of its two acts found another device's lock: from then on it waits for the second.
  var look: LookIntoALock?
}

/// The other device's lock that a delete found is opened, to see whether it holds the text that was shown.
struct LookIntoALock {
  /// That lock, then what each write of this device's since left of it.
  var found: ContentDigest
  /// An edit typed behind the press was written over it.
  var isTypedOn = false
  let task: Task<Void, Never>
}

/// A content by the digest of its bytes, where only equality is asked and the content can be long.
///
/// Not shown, as a digest tells whether a text that somebody guesses is the one.
enum ContentDigest: Equatable, NotShown {
  case text(SHA256.Digest)
  case locked(SHA256.Digest)

  init(_ content: Content) {
    switch content {
    case .text(let text): self = .text(Self.digest(of: text))
    case .locked(let lock): self = .locked(SHA256.hash(data: lock.bytes))
    }
  }

  static func digest(of text: String) -> SHA256.Digest {
    SHA256.hash(data: Data(text.utf8))
  }
}

/// What the screen showed of a note: the content that the store held of it, and for a lock the text in it.
struct Shown: Equatable, NotShown {
  private(set) var content: ContentDigest
  /// The text's, which a blob does not say: nil where the screen has shown that blob's lock alone, and never its text.
  let text: SHA256.Digest?

  init(_ content: Content, reading text: String? = nil) {
    self.content = ContentDigest(content)
    self.text =
      switch self.content {
      case .text(let shown): shown
      case .locked: text.map(ContentDigest.digest)
      }
  }

  /// This device sealed `old` in `new`, with the text as it was.
  mutating func move(from old: Content, to new: LockedNote) {
    if content == ContentDigest(old) { content = ContentDigest(.locked(new)) }
  }
}

/// The row that a Lock press's seal left, and what it sealed.
private struct SealedNote: NotShown {
  let row: Note
  let text: String
  let key: LockedNoteKey
}

/// A press of Change Password. The next one can be pressed once the form no longer works, which is before this one's task
/// has ended.
private struct ChangeAttempt {
  let token: UUID
  let task: Task<Void, Never>
  var hasSentItsRecord = false
}

private struct SealingPress {
  let noteID: String
  let task: Task<Void, Never>
  /// The note is sealed, or the press says why it is not.
  var hasEnded = false
}

/// What was typed into a note's editor and no read of the store has given back: the editor shows it over the row's text
/// or the open copy's, which a read that started before the last edit's write may still hold.
struct Typing: NotShown {
  /// The last edit's text.
  var text: String
  let run: EditRun
  /// The store refused an edit and took none since: the typing stands, with its sentence, until it takes one.
  var isRefused = false

  /// Whether the editor goes on with this text though the note's open copy is closed or replaced: no other place holds a
  /// refused edit, and one that waits is written over whatever the row holds by then.
  @MainActor
  var outlastsItsCopy: Bool { isRefused || (run.isOfALockedNote && run.waiting > 0) }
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
  let isOfALockedNote: Bool
  let clearedSelection: Bool
  /// Its Undo was refused: the sentence that says to try again stands with it.
  var isRefused = false
  /// Its timer ends this offer only: a later delete's offer has another, and one made again as its Undo was refused.
  let token = UUID()
}

/// An Undo that the store refuses is said by its offer (`UndoOffer.isRefused`).
enum StoreRefusal: Equatable {
  case create
  case delete
  /// Of an empty note, which is deleted as it is left and as the notes screen is entered, with no press of Delete.
  case discard
  case read

  var nameInTheLog: StaticString {
    switch self {
    case .create: "create"
    case .delete: "delete"
    case .discard: "discard"
    case .read: "read"
    }
  }

  var message: Message {
    switch self {
    case .create:
      return .couldNotCreate
    case .delete, .discard:
      return .couldNotDelete
    case .read:
      return .couldNotRead
    }
  }
}

/// Not shown, as a sync's sentence quotes the title of a refused note.
enum AttentionLine: Equatable, NotShown {
  /// A delete left its note, which holds another content than the screen showed.
  case changedBeforeDelete
  /// With the button "Use This Server…".
  case serverWithoutTheNotes
  /// The same, and behind its words that a password change failed whose form was gone by then.
  case serverWithoutTheNotesAndChangeFailed(Message)
  /// A password change failed whose form was gone by then.
  case changeFailed(Message)
  case sync(String, needsAction: Bool)
  case storeFailure(Message)
  case changeNotFinished
  case leftNotes(LeftNotes)
  /// A password change finished whose form was gone by then, and left no note to name.
  case passwordChanged
  case undoOffer

  /// The first line that stands, in this order, or nil when none does.
  init?(
    isChangedBeforeDelete: Bool, unseenChangeEnd: UnseenChangeEnd?, status: SyncStatus,
    listFailure: Message?, changeNotFinished: Bool, leftNotes: LeftNotes,
    isUndoOffered: Bool
  ) {
    // The answer to the last press, which a sync's sentence that stands for days would leave unsaid
    if isChangedBeforeDelete {
      self = .changedBeforeDelete
      return
    }
    if case .failed(let why) = unseenChangeEnd {
      self =
        if case .serverWithoutTheNotes = status {
          .serverWithoutTheNotesAndChangeFailed(why)
        } else {
          .changeFailed(why)
        }
      return
    }
    switch status {
    case .failed(let message):
      self = .sync(message, needsAction: true)
      return
    case .retrying(let message):
      self = .sync(message, needsAction: false)
      return
    case .serverWithoutTheNotes:
      self = .serverWithoutTheNotes
      return
    case .idle, .needsUnlock:
      break
    }
    if let listFailure {
      self = .storeFailure(listFailure)
    } else if changeNotFinished {
      self = .changeNotFinished
    } else if !leftNotes.isEmpty {
      self = .leftNotes(leftNotes)
    } else if unseenChangeEnd == .finished {
      self = .passwordChanged
    } else if isUndoOffered {
      self = .undoOffer
    } else {
      return nil
    }
  }

  var offersToUseThisServer: Bool {
    switch self {
    case .serverWithoutTheNotes, .serverWithoutTheNotesAndChangeFailed:
      return true
    case .changedBeforeDelete, .changeFailed, .sync, .storeFailure, .changeNotFinished, .leftNotes,
      .passwordChanged, .undoOffer:
      return false
    }
  }

  var isError: Bool {
    switch self {
    case .sync(_, let needsAction):
      return needsAction
    case .changedBeforeDelete, .serverWithoutTheNotes, .serverWithoutTheNotesAndChangeFailed,
      .changeFailed, .storeFailure, .leftNotes:
      return true
    case .changeNotFinished, .passwordChanged, .undoOffer:
      return false
    }
  }
}

/// Each is another one, though the session held the same password at both.
struct ChangeInDoubt: Equatable {
  let password: Password
  private let id = UUID()

  init(from password: Password) {
    self.password = password
  }
}

/// A note sealed anew under another password.
struct RewrappedNote: Equatable, Sendable {
  let id: String
  let oldBlob: LockedNote
  let new: OpenLock

  var change: BlobChange { BlobChange(id: id, expected: oldBlob, blob: new.blob) }
}

/// A change's write the store refused, retried before every sync and every change.
struct KeptCommit: Equatable {
  let current: Password
  let new: Password
  let notes: [RewrappedNote]
  /// The device uses another server by now: the locked notes beside its own ones may be of that server, whose password
  /// this change is not about.
  var movesItsOwnNotesAlone = false
}

struct ChangeForm: Equatable {
  var isShown = false
  var isWorking = false
  var failure: Message?
  /// Of the last change, where it ended with the form gone: it stands until the next press that a list's sentence ends
  /// with (`Session.endWhatThePressesBeforeLeftSaid`), or the form is opened again.
  var unseenEnd: UnseenChangeEnd?
}

/// How a password change ended that no form was there to show.
enum UnseenChangeEnd: Equatable {
  case finished
  case failed(Message)
}

/// The one clock rows are dated by, the fake server's included.
func millisecondsSince1970() -> Int {
  Int(Date.now.timeIntervalSince1970 * 1000)
}

enum ChangeEnd: Equatable {
  /// The record took the new password; the commit and its settle are still to run.
  case recordTook(new: Password)
  case finished
  case serverWithoutTheNotes
  case failed(Message)
  /// Another device changed the record first.
  case beaten
}

enum SealEnd: Equatable {
  case sealed
  /// Nothing is left to lock: the note is gone, or another device locked it and nothing typed into it here stands plain.
  case gone
  case serverWithoutTheNotes
  case refused
  case unreachable
  case otherForm
  case damaged
  case failed
  /// It failed, and another device's lock is in the note: a copy of what was typed into it here stands plain.
  case failedOverAnotherLock
}

enum OpenEnd: Equatable {
  case opened
  case moved
  /// The note's last words were sealed in it since, as this device had just locked it: it stays closed.
  case lockedHere
  case gone
  case unreadable
  case rowUnreadable
  case wrongPassword
  /// The note refused a password the record takes: it was locked with another. A typed one is adopted when the
  /// session holds none.
  case refused(adopting: Password?)
  /// The note refused a typed password and the record could not say whether it is the account's.
  case unconfirmed(Message)

  /// The words of the program alone, so nothing that an end carries can come into them.
  var nameInTheLog: StaticString {
    switch self {
    case .opened: "opened"
    case .moved: "moved"
    case .lockedHere: "over the last words of the note that this device had just locked"
    case .gone: "gone"
    case .unreadable: "unreadable"
    case .rowUnreadable: "rowUnreadable"
    case .wrongPassword: "wrongPassword"
    case .refused: "refused"
    case .unconfirmed(.noConnection): "unconfirmed: the server is out of reach"
    case .unconfirmed(.otherForm): "unconfirmed: the server is of another form"
    case .unconfirmed(.keyringUnusable): "unconfirmed: the record is unusable"
    case .unconfirmed(.couldNotUnlock): "unconfirmed: the record was not checked, for another cause"
    case .unconfirmed: "unconfirmed, by a message that has no name in the log"
    }
  }
}

/// The session's password after a flow's answer.
enum PasswordEdit: Equatable {
  case keep
  case set(Password)
  /// Taken only when the session holds none.
  case adopt(Password)
  case drop
  /// The record refused this password: dropped while the session still holds it.
  case stale(Password)

  func applied(to held: Password?) -> Password? {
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

/// Not shown, as what is searched for is of a note's text.
struct Session: NotShown {
  /// Memory only, never the Keychain: a device that holds only the Keychain key stays locked out.
  var password: Password?
  /// The last change of this device's that ended with no word of who was first, until the record opens once more under the
  /// password that the session held then: a refusal of that password says nothing of another device, as the record may hold
  /// this change.
  var changeInDoubt: ChangeInDoubt?
  var notes: [Note] = [] {
    didSet { listsTaken &+= 1 }
  }
  /// What the change that lands does to the runs of what is typed, in its order. The acts that write the edits hold the
  /// same runs, so a run is no part of the value that a session is: a change made on a session that is then dropped may not
  /// touch one, and `land` makes these once, on the session that stands.
  private var changesOfRuns: [(run: EditRun, change: ChangeOfARun)] = []

  private enum ChangeOfARun {
    case move(from: Content, to: OpenLock)
    case goOn(over: OpenLock)
  }

  @MainActor
  mutating func changeTheRuns() {
    for (run, change) in changesOfRuns {
      switch change {
      case .move(let content, let lock): run.move(from: content, to: lock)
      case .goOn(let copy): run.goOn(over: copy)
      }
    }
    changesOfRuns = []
  }

  /// Tells one list from the next without a look at their rows.
  private var listsTaken: UInt = 0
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

  /// Opens `id`. The editor is given the copy's text, but where it goes on with what was typed on the copy before.
  @MainActor
  mutating func show(_ text: String, openedAs lock: OpenLock, for id: String) {
    dropTyping(of: id)
    let run = typing[id]?.run ?? EditRun(over: lock)
    changesOfRuns.append((run, .goOn(over: lock)))
    openCopies[id] = OpenCopy(lock: lock, text: text, run: run)
  }

  @MainActor
  mutating func closeCopy(_ id: String) {
    openCopies[id] = nil
    dropTyping(of: id)
  }

  mutating func select(_ id: String?) {
    selected = id.map { Selected(id: $0) }
  }

  @MainActor
  private mutating func dropTyping(of id: String) {
    guard typing[id]?.outlastsItsCopy == false else { return }
    typing[id] = nil
  }

  @MainActor
  mutating func type(_ text: String, into id: String, in run: EditRun) {
    typing[id] = Typing(text: text, run: run, isRefused: typing[id]?.isRefused ?? false)
    if changedBeforeDelete == id { changedBeforeDelete = nil }
    if run.isOfALockedNote { goOnOverTheOpenCopy(of: id, in: run) }
  }

  /// The editor shows the text of `run` over the note's open copy, so what is typed next is typed over what `run` was.
  @MainActor
  private mutating func goOnOverTheOpenCopy(of id: String, in run: EditRun) {
    guard let copy = openCopies[id] else { return }
    changesOfRuns.append((run, .goOn(over: copy.lock)))
    openCopies[id]?.run = run
  }

  /// The store refused the edit that left `text`: the last text typed stands, this one or a later one's.
  @MainActor
  mutating func refuseEdit(of id: String, to text: String, in run: EditRun) {
    var refused = typing[id] ?? Typing(text: text, run: run)
    guard refused.run === run else { return }
    refused.isRefused = true
    typing[id] = refused
    goOnOverTheOpenCopy(of: id, in: run)
  }

  mutating func takeEdit(of id: String, in run: EditRun) {
    guard typing[id]?.run === run else { return }
    typing[id]?.isRefused = false
  }

  /// The store took an edit into the conflict copy `copyID` beside `locked`, the note that it was typed into. What was typed
  /// into an open locked note ends that note's open copy, which holds the text from before: shown again, it would be typed
  /// on, over the text in the conflict copy. An edit that waits goes on in its run.
  @MainActor
  mutating func takeEdit(
    of id: String, intoTheCopy copyID: String, beside locked: Note, intoLock: Bool, in run: EditRun
  ) {
    takeEdit(of: id, in: run)
    // Opened before this edit, it shows the text without it
    if openCopies[copyID] != nil { closeCopy(copyID) }
    guard intoLock else { return }
    showWritten([locked])
    closeCopy(id)
    if password == nil { showAnotherDevicesLock(of: id) }
  }

  /// Leaving a note drops the typing of a refused edit, once no edit of it waits. One the store took stays until the
  /// list is read: the row listed still holds the text from before it.
  @MainActor
  mutating func dropRefusedTypingIfLeft(of id: String) {
    guard selected?.id != id, let left = typing[id], left.isRefused, left.run.waiting == 0
    else { return }
    typing[id] = nil
    // The editor shows the copy's own text to one who comes back
    if let lock = openCopies[id]?.lock { openCopies[id]?.run = EditRun(over: lock) }
  }

  /// The notes the person deleted on this device, until one is there again: what is typed into a note that is gone and is
  /// not among them, deleted on another device or discarded here as empty, brings it back.
  private(set) var deletedHere: Set<String> = []

  mutating func noteDeletedHere(_ id: String) {
    deletedHere.insert(id)
  }

  private(set) var pressedDeletes: [PressedDelete] = []
  /// The note that a delete left, as another device had changed it: its sentence stands until the next delete is pressed,
  /// the note is typed into, left or gone, or another one is selected.
  private(set) var changedBeforeDelete: String?

  /// What the screen showed last of each note that is behind a lock now, or gone, as another device's edit brings one back
  /// behind a lock: a sync or a Lock press can have put a text into it since that nothing shows until the note is opened.
  /// It ends as the note's text is on the screen again. Where the screen says that another device locked or changed the
  /// note, that lock is what it showed. A note is not in it whose text the screen has not shown in this session.
  ///
  /// `recordWhatIsHidden` begins and ends the entries after each change that lands. The changes that say another content of
  /// a hidden note on the screen, or write one themselves, put that in its entry first: an edit that is written, a note that
  /// was changed before its delete, a password change that moves the note, a seal.
  ///
  /// An entry is some digests long, whatever the note is, and there is one for a note at most.
  private var shownBehindLock: [String: Shown] = [:]
  /// The note of which the screen says, by the change that lands, that another device locked it or changed its lock.
  private var lockedElsewhere: String?

  /// Keeps the record by what a change of the session took off the screen and put on it: `before` is the session as it
  /// was. `land` calls it after every change, and nothing else does. What a change put in the record itself stands.
  @MainActor
  mutating func recordWhatIsHidden(since before: Session) {
    var hidden = before.openCopies.keys.filter { openCopies[$0] == nil }
    if listsTaken != before.listsTaken {
      let plain = Set(notes.filter { !$0.isLocked }.map(\.id))
      hidden += before.notes.filter { !$0.isLocked && !plain.contains($0.id) }.map(\.id)
      for id in plain { shownBehindLock[id] = nil }
    }
    for id in hidden where shownBehindLock[id] == nil && openCopies[id] == nil {
      let row = notes.first { $0.id == id }
      guard row?.isLocked != false else { continue }
      if let row, password == nil, id == selected?.id, before.openCopies[id] == nil {
        // With no password in the session the prompt takes the place of the text at once
        shownBehindLock[id] = Shown(row.content)
      } else {
        shownBehindLock[id] = before.shownText(of: id)
      }
    }
    if let id = selected?.id, let copy = openCopies[id],
      // In the place of the copy's text the editor shows a refused edit that was typed over another one
      typing[id].map({ $0.run.held == .locked(copy.lock.blob) }) ?? true
    {
      shownBehindLock[id] = nil
    }
    if let id = lockedElsewhere {
      lockedElsewhere = nil
      // A prompt over the lock that the text was last shown of says nothing new
      if selected?.id == id, let row = notes.first(where: { $0.id == id }),
        let last = shownBehindLock[id], last.content != ContentDigest(row.content)
      {
        shownBehindLock[id] = Shown(row.content)
      }
    }
  }

  /// What the screen showed of a note whose text the list or the editor held.
  @MainActor
  private func shownText(of id: String) -> Shown? {
    if let row = notes.first(where: { $0.id == id }), !row.isLocked { return shown(of: row) }
    return openCopies[id].map { shown(of: $0, id) }
  }

  @MainActor
  mutating func pressDelete(of note: Note) -> UUID {
    endWhatThePressesBeforeLeftSaid()
    let press = PressedDelete(noteID: note.id, shown: shown(of: note), password: password)
    pressedDeletes.append(press)
    return press.token
  }

  /// What is typed into a note, or was before it was left, may not be in the list yet: its run says what the editor knows
  /// of the store's. A note shown locked is what the list holds, whatever was typed into it before, but where another text
  /// was on the screen before its lock was.
  @MainActor
  private func shown(of note: Note) -> Shown {
    if note.isLocked, let before = shownBehindLock[note.id] { return before }
    if let copy = openCopies[note.id] { return shown(of: copy, note.id) }
    return Shown(note.isLocked ? note.content : typing[note.id]?.run.held ?? note.content)
  }

  @MainActor
  private func shown(of copy: OpenCopy, _ id: String) -> Shown {
    let held = (typing[id]?.run ?? copy.run).held
    // A refused edit stands over the note opened again in the place of its text, which the screen has not shown
    return Shown(held, reading: held == .locked(copy.lock.blob) ? copy.text : nil)
  }

  /// The press at the first of its acts. It stays among those that wait until its last one takes it.
  func pressedDelete(_ token: UUID) -> PressedDelete? {
    pressedDeletes.first { $0.token == token }
  }

  mutating func takePressedDelete(_ token: UUID) -> PressedDelete? {
    guard let place = pressedDeletes.firstIndex(where: { $0.token == token }) else { return nil }
    return pressedDeletes.remove(at: place)
  }

  mutating func pressedDelete(_ token: UUID, looks look: LookIntoALock) {
    guard let place = pressedDeletes.firstIndex(where: { $0.token == token }) else { return }
    pressedDeletes[place].look = look
  }

  /// The store took an edit, whose text was on the screen as it was typed: also where the note is behind a lock by now, as
  /// another device's lock closed its copy since.
  mutating func showWrittenEdit(of id: String, _ digested: @autoclosure () -> Shown) {
    guard shownBehindLock[id] != nil || pressedDeletes.contains(where: { $0.noteID == id }) else {
      return
    }
    let shown = digested()
    if shownBehindLock[id] != nil { shownBehindLock[id] = shown }
    moveDeletes(of: id, to: shown)
  }

  /// A write of this device's left the note as `shown`. A delete that waits for the first of its acts was pressed after it
  /// was asked for, and one that waits for the second before.
  mutating func moveDeletes(of id: String, to shown: Shown) {
    for place in pressedDeletes.indices where pressedDeletes[place].noteID == id {
      if pressedDeletes[place].look == nil {
        pressedDeletes[place].shown = shown
      } else {
        pressedDeletes[place].look?.found = shown.content
        pressedDeletes[place].look?.isTypedOn = true
      }
    }
  }

  /// A delete found `note` with another content than the screen showed. It is shown as it is: the open copy goes, and a
  /// refused edit. An edit typed since the press goes on with the note, which is to hold its text and not this one.
  @MainActor
  mutating func showChangedBeforeDelete(_ note: Note) {
    showWritten([note])
    openCopies[note.id] = nil
    guard typing[note.id].map({ $0.run.waiting > 0 }) != true else { return }
    typing[note.id] = nil
    // What the sentence is said of, and no lock that comes after it
    shownBehindLock[note.id] = note.isLocked ? Shown(note.content) : nil
    changedBeforeDelete = note.id
  }

  /// A delete, an Undo, a New Note or a selection is pressed: the list's line is for its answer now, and no longer for that
  /// of a delete that left its note, but where that is the note selected, nor for the end of a password change.
  mutating func endWhatThePressesBeforeLeftSaid(selecting selected: String? = nil) {
    if changedBeforeDelete != selected { changedBeforeDelete = nil }
    change.unseenEnd = nil
  }

  /// Takes the list a read gave. It was read after every edit the store took, so each such typing ends, whatever its
  /// row holds: the text typed, or one a sync brought since.
  @MainActor
  mutating func takeList(_ rows: [Note]) {
    let ids = Set(rows.map(\.id))
    notes = rows
    let ended = typing.filter { !$0.value.isRefused && $0.value.run.waiting == 0 }
    for (id, typed) in ended {
      typing[id] = nil
      // The editor shows the copy's own text again, which a run that ended in a conflict copy was not typed over
      if let copy = openCopies[id], copy.run === typed.run,
        typed.run.held != .locked(copy.lock.blob)
      {
        openCopies[id]?.run = EditRun(over: copy.lock)
      }
    }
    deletedHere.subtract(ids)
    if let left = changedBeforeDelete, !ids.contains(left) { changedBeforeDelete = nil }
    if !notDiscarded.isEmpty {
      notDiscarded.formIntersection(rows.filter { $0.text == "" }.map(\.id))
      if notDiscarded.isEmpty { endRefusal(of: .discard) }
    }
  }

  /// The screen says under the selected note, or in its prompt, that another device locked it or changed its lock: that
  /// lock is what it shows, and none that comes behind it.
  mutating func showAnotherDevicesLock(of id: String) {
    lockedElsewhere = id
  }

  /// Puts each row a write of this session left, or found locked, in its place in the list, ahead of the read that follows
  /// the write: a locked note is not shown plain until then. One the list holds no longer stays out of it.
  mutating func showWritten(_ rows: [Note]) {
    let written = Dictionary(rows.map { ($0.id, $0) }) { row, _ in
      stopTheProgram("two of the rows written are of note \(id: row.id)")
    }
    notes = notes.map { written[$0.id] ?? $0 }
  }

  /// A Lock press found `note` locked by another device. Selected still, it has the look of a note locked again: opened by
  /// itself, under a password that both devices lock with, it would read as a press that did nothing.
  @MainActor
  mutating func showFoundLocked(_ note: Note) {
    showWritten([note])
    if selected?.id == note.id { selected?.locked = LockedState(isRelocked: true) }
  }

  /// Each note this device moved to another password, its row in the list, its seal here, its open copy and what is typed
  /// over it: `rows` are the ones the store took.
  ///
  /// An open copy of another blob than the one that was moved stays as it is: a pull wrote the row since it was opened.
  @MainActor
  mutating func adopt(_ rows: [Note], movedBy changes: [RewrappedNote]) {
    showWritten(rows)
    let taken = Set(rows.map(\.id))
    for change in changes where taken.contains(change.id) {
      moveSeal(of: change.id, from: change.oldBlob, to: change.new.blob)
      moveRuns(of: change.id, from: .locked(change.oldBlob), to: change.new)
      guard openCopies[change.id]?.lock.blob == change.oldBlob else { continue }
      openCopies[change.id]?.lock = change.new
    }
  }

  /// The sentence of a server without the notes ends with the sync that no longer finds it so.
  mutating func endTheSentenceOfAServerWithoutTheNotes() {
    switch seal {
    case .refused(_, .serverWithoutTheNotes):
      seal = nil
    case .sheet(var sheet) where sheet.failure == .serverWithoutTheNotes:
      sheet.failure = nil
      seal = .sheet(sheet)
    case .pressing, .refused, .sheet, nil:
      break
    }
    if change.failure == .serverWithoutTheNotes { change.failure = nil }
  }

  /// The Lock press on `noteID` ended with no word of another device while a change of this device's was out, and that one
  /// was first.
  mutating func sayAnotherDeviceWasFirst(ofThePressOn noteID: String) {
    guard password == nil, seal == .refused(noteID: noteID, failure: .couldNotLock) else { return }
    seal = .refused(noteID: noteID, failure: .changedElsewhere)
  }

  /// Ends what an open of the selected note said, or asked for, before a password change moved it. A note that was locked
  /// again stays so: nothing opens it but its Unlock.
  mutating func endTheLastOpensSentence() {
    let isRelocked = selected?.locked?.isRelocked == true
    selected?.locked = isRelocked ? LockedState(isRelocked: true) : nil
  }

  /// The run of what is typed into `id`, and that of its open copy: most often one.
  @MainActor
  private mutating func moveRuns(of id: String, from content: Content, to lock: OpenLock) {
    for run in [typing[id]?.run, openCopies[id]?.run].compactMap(\.self) {
      changesOfRuns.append((run, .move(from: content, to: lock)))
    }
    shownBehindLock[id]?.move(from: content, to: lock.blob)
    for place in pressedDeletes.indices where pressedDeletes[place].noteID == id {
      pressedDeletes[place].shown.move(from: content, to: lock.blob)
      if pressedDeletes[place].look?.found == ContentDigest(content) {
        pressedDeletes[place].look?.found = ContentDigest(.locked(lock.blob))
      }
    }
  }

  /// A Lock press sealed `text`, the plain note's or its typing's copy's.
  @MainActor
  mutating func adopt(sealed: Note, from text: String, under key: LockedNoteKey) {
    if let row = notes.first(where: { $0.id == sealed.id }), !row.isLocked {
      // This device's own lock says nothing of a text that a sync brought before it, prompt or none
      shownBehindLock[sealed.id] = shown(of: row)
      showWritten([sealed])
    }
    guard let blob = sealed.blob else { return }
    sealedHere[sealed.id] = blob
    moveRuns(of: sealed.id, from: .text(text), to: OpenLock(blob: blob, key: key))
    if selected?.id == sealed.id { selected?.locked = LockedState() }
  }

  /// A note that this session sealed is sealed here still in the blob that this device put in that one's place. One in the
  /// place of another device's blob is not: that blob had ended it.
  private mutating func moveSeal(of id: String, from replaced: LockedNote, to blob: LockedNote) {
    if sealedHere[id] == replaced { sealedHere[id] = blob }
  }

  /// The store took an edit of an open locked note: the copy, where it is open still, is of what the row holds now.
  /// `replaced` is the content that the row held before, nil where that was not what the edit was typed over.
  @MainActor
  mutating func takeLockedEdit(
    _ row: Note, _ text: String, over replaced: Content?, under key: LockedNoteKey, in run: EditRun
  ) {
    showWritten([row])
    guard let blob = row.blob else { return }
    if case .locked(let old) = replaced { moveSeal(of: row.id, from: old, to: blob) }
    // The last words of the note that a Lock press closed: it stays closed, whatever else its row held
    if run.isSealedHere, openCopies[row.id] == nil { sealedHere[row.id] = blob }
    if openCopies[row.id] != nil {
      openCopies[row.id] = OpenCopy(lock: OpenLock(blob: blob, key: key), text: text, run: run)
    }
  }

  var sealedHere: [String: LockedNote] = [:]
  var opening: Set<String> = []
  var seal: Seal?
  var change = ChangeForm()
  var keptCommit: KeptCommit?
  /// A kept commit's write and settle while they run: a change pressed meanwhile waits for them.
  var commitLanding: Task<Void, Never>?
  var undoOffer: UndoOffer?
  /// What the store refused and has not taken since, each kind once, the newest last.
  private(set) var storeRefusals: [StoreRefusal] = []

  /// The empty notes whose discard the store refused since one landed. Once none of them is there and empty, by a delete, a
  /// key typed or a sync, nothing is left to discard and its sentence ends as by a discard that lands.
  private var notDiscarded: Set<String> = []

  mutating func refuse(_ attempt: StoreRefusal) {
    endRefusal(of: attempt)
    storeRefusals.append(attempt)
  }

  mutating func refuseDiscard(of id: String) {
    let before = notDiscarded
    refuse(.discard)
    notDiscarded = before.union([id])
  }

  mutating func endRefusal(of attempt: StoreRefusal) {
    storeRefusals.removeAll { $0 == attempt }
    if attempt == .discard { notDiscarded = [] }
  }

  var status: SyncStatus = .idle
  /// The last edit's wait: an edit after it restarts the wait.
  var syncWait: UUID?
  var serverSwitch: ServerSwitch?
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
  /// The wraps of the locked notes that a password change left on the password they were locked with. What is typed into
  /// such a note, an undone delete and a conflict copy of it keep its wrap, so it is named as long as the list has it; a
  /// move to another password makes another wrap. Outlives the session; a relaunch ends it, and so does the move to another
  /// server, where every locked note is on the password it was locked with.
  private var leftWraps: Set<Data> = []
  /// Whether a password change has moved the locked notes since the launch. No view reads it.
  @ObservationIgnored private var haveNotesMoved = false
  /// Bumped by every entry to a route: a result that began under another generation lands nothing.
  private var routeGeneration: UInt = 0
  /// The number of the last read of the list issued. The store reads side by side, so a later read may land
  /// first: one issued before it then lands nothing.
  private var lastListRead: UInt = 0
  /// The last act asked for, each begun once the one before it ended.
  private var lastAct: Task<Void, Never>?
  /// The acts asked for that have not ended: no view reads it.
  @ObservationIgnored private(set) var actsLeft = 0
  /// What runs beside the acts and has not ended (`beside`): no view reads it.
  @ObservationIgnored private(set) var besideTheActsLeft = 0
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
  /// Whether a password change is sent whose answer has not landed: no view reads it.
  @ObservationIgnored private var isChangeUnanswered = false
  /// How many password changes of this device's the record took: the new password may be the one the session held.
  @ObservationIgnored private var changesTaken: UInt = 0
  /// A password change from its press to its end: no view reads it.
  @ObservationIgnored private var changeAttempt: ChangeAttempt?
  /// The looks at locked notes that a change may have left (`look`), until each has named its note or not: no view reads it.
  @ObservationIgnored private var looksAtLockedNotes: [UUID: Task<Void, Never>] = [:]
  /// While the app holds time of iOS's to write in, out of sight.
  @ObservationIgnored private var givesTimeBack: (@MainActor () -> Void)?

  private let store: LocalStore
  private let sync: Sync
  private let api: any NotesAPI
  private let keychain: MasterKeychain
  private let idiom: Idiom
  private let waits: Waits
  private let runAfter: RunAfter
  private let timeGoneBy: TimeGoneBy
  /// Awaited before each derivation, off the main actor: a unit test holds one here.
  private let beforeDerivation: @Sendable () async -> Void
  /// Awaited before each read of the list in a session: a unit test holds one here.
  private let beforeListRead: @Sendable () async -> Void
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
    calendar: Calendar = .autoupdatingCurrent, waits: Waits = .standard,
    runAfter: @escaping RunAfter = runAfterBySystemClock,
    timeGoneBy: @escaping TimeGoneBy = timeGoneByOnTheSystemClock,
    beforeDerivation: @escaping @Sendable () async -> Void = {},
    beforeListRead: @escaping @Sendable () async -> Void = {}
  ) {
    self.api = api
    self.keychain = keychain
    self.idiom = idiom
    self.store = store
    self.now = now
    self.locale = locale
    self.calendar = calendar
    self.waits = waits
    self.runAfter = runAfter
    self.timeGoneBy = timeGoneBy
    self.beforeDerivation = beforeDerivation
    self.beforeListRead = beforeListRead
    sync = Sync(
      store: store, api: api, locale: locale, calendar: calendar, now: now,
      masterKey: { () async throws(KeychainReadFailure) -> SymmetricKey? in
        try await keychain.masterKey()
      })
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
      // Its sentence tells the person to delete it again
      if note.id == session.changedBeforeDelete { return true }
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

  /// What the editor holds that shows the selected note, as its next key is to say.
  ///
  /// A refused edit of an open locked note is shown over a row that another device made plain too, and is no plain note's.
  var editedNote: EditedNote {
    guard let session, let id = session.selected?.id else { return .plain }
    if let copy = session.openCopies[id] { return .openLocked(copy.run) }
    guard let run = session.typing[id]?.run, run.isOfALockedNote else { return .plain }
    return .openLocked(run)
  }

  func rowLines(of note: Note) -> Decisions.RowLines {
    Decisions.rowLines(
      of: note.content, updatedAt: note.updatedAt, now: now(), locale: locale, calendar: calendar)
  }

  func message(of left: LeftNotes) -> Message {
    .changedLeftNotes(left, now: now(), locale: locale, calendar: calendar)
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

  var storeFailures: [StoreRefusal] {
    session?.storeRefusals ?? []
  }

  var status: SyncStatus {
    session?.status ?? .idle
  }

  var serverSwitch: ServerSwitch? {
    session?.serverSwitch
  }

  /// A refused edit's sentence, or a refused read's while a note is open: both stand under the note.
  var noteStoreFailure: Message? {
    guard let session, let selected = session.selected else { return nil }
    if session.typing[selected.id]?.isRefused == true {
      return .couldNotEdit
    }
    return session.storeRefusals.contains(.read) ? .couldNotRead : nil
  }

  var attentionLine: AttentionLine? {
    attentionLine(isChangedBeforeDelete: session?.changedBeforeDelete != nil)
  }

  /// The line where it stands under the open note: "This note" is said of that one alone.
  var attentionLineUnderNote: AttentionLine? {
    let changed = session?.changedBeforeDelete
    return attentionLine(isChangedBeforeDelete: changed != nil && changed == selectedNoteID)
  }

  private func attentionLine(isChangedBeforeDelete: Bool) -> AttentionLine? {
    guard let session else { return nil }
    return AttentionLine(
      isChangedBeforeDelete: isChangedBeforeDelete,
      unseenChangeEnd: session.change.unseenEnd,
      status: session.status,
      listFailure: Decisions.refusalSaidFirst(
        session.storeRefusals, isUndoRefused: session.undoOffer?.isRefused == true,
        isNoteOpen: session.selected != nil),
      changeNotFinished: session.keptCommit != nil,
      leftNotes: leftNotesStillInList(session.notes),
      isUndoOffered: session.undoOffer != nil)
  }

  private func leftNotesStillInList(_ notes: [Note]) -> LeftNotes {
    var left = LeftNotes()
    guard !leftWraps.isEmpty else { return left }
    for note in notes {
      guard let blob = note.blob, leftWraps.contains(blob.wrap) else { continue }
      if blob.isOfAKnownForm {
        left.ofAKnownForm.append(note.updatedAt)
      } else {
        left.ofALaterForm.append(note.updatedAt)
      }
    }
    return left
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
    // The menu's Lock Note is there under the server's window or form, over which its sheet would open
    return session?.serverSwitch == nil
      && Decisions.takesLockPress(canLock: canLock, seal: session?.seal)
  }

  /// The note that the menu's Delete Note takes: the selected one, where its row can be seen. The menu is there under a
  /// sheet too, over which nothing in the list is pressed.
  private var noteToDeleteByTheMenu: Note? {
    guard let session, session.serverSwitch == nil, lockSheet == nil else { return nil }
    return visibleNotes.first { $0.id == session.selected?.id }
  }

  var isDeleteNoteEnabled: Bool { noteToDeleteByTheMenu != nil }

  /// A note is written only inside a session: one written before it begins is discarded by the session's start.
  var isNewNoteEnabled: Bool {
    session != nil
  }

  // MARK: The one door for every result

  /// The session's one writer, the password's included: a result that began under an earlier generation lands
  /// nothing, so every writer is handed the generation it began under and none writes after an await without it.
  ///
  /// Where `change` takes the editor of the selected note away (another device's lock or delete, a copy closed), the words
  /// an input method still composes in it are asked for first, and `change` is made again on the session they left: it
  /// changes that session alone, so the first time leaves nothing behind (`Session.changesOfRuns`).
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
    var before = standing
    if let editor, standing.showsEditor, !session.showsEditor,
      standing.selected?.id == session.selected?.id
    {
      editor.finishComposing()
      guard case .notes(let withTheWords) = route else {
        stopTheProgram(
          "the words of an editor were typed, and the session they were typed in is gone")
      }
      (before, session) = (withTheWords, withTheWords)
      session.password = edit.applied(to: session.password)
      change(&session)
    }
    session.changeTheRuns()
    session.recordWhatIsHidden(since: before)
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
      // A cancellation ends the sleep, and the look at it below ends the start
      try? await Task.sleep(for: waits.launchFloor)
      let destination = await next
    #else
      let destination = await launchRoute()
    #endif
    // The view that began the start is gone, and a read that it cancelled says nothing of the server: the route stays
    // as it is, and the view that comes next starts anew
    guard generation == routeGeneration, !Task.isCancelled else { return }
    await go(destination)
    await syncNow()
  }

  private func launchRoute() async -> Decisions.LaunchRoute {
    guard let prompt = Decisions.unlockPrompt(after: await keychain.read()) else { return .notes }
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
      recheckLater(routeGeneration)
    }
  }

  /// The tailnet can come back without the app ever deactivating, so becoming active alone may never recheck. A recheck
  /// that still reaches no server enters the screen anew, which begins the wait for the next.
  private func recheckLater(_ generation: UInt) {
    runAfter(waits.recheck) { [weak self] in await self?.recheck(generation) }
  }

  /// The screen stays while the read runs: a spinner would flicker over it every recheck while the tailnet is down.
  private func recheck(_ generation: UInt) async {
    guard generation == routeGeneration, case .noConnection(let prompt, _) = route else { return }
    let answer = await readRecord()
    guard generation == routeGeneration else { return }
    await go(Decisions.route(after: answer, prompt: prompt))
  }

  func beginSetup(password: Password) async {
    guard case .setup(let form) = route, !form.isWorking else { return }
    let generation = routeGeneration
    route = .setup(FormState(isWorking: true))
    do {
      let made = try await makeKey(under: password)
      guard generation == routeGeneration else { return }
      if let key = made {
        await keychain.save(key)
        await enterNotes(password: password)
        await syncNow()
      } else {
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

  /// A master key whose record the server took under `password`; nil where the server has a record. It is asked before each
  /// put, as the form that makes a password can stand for days.
  private func makeKey(under password: Password) async throws -> SymmetricKey? {
    let (key, keyring) = try await runCrypto {
      let masterKey = NotesCrypto.makeMasterKey()
      let blob = try NotesCrypto.makeKeyring(masterKey: masterKey, password: password)
      return (masterKey, blob)
    }
    for _ in 1...Self.mostPutsOfARecord {
      let read = try await api.keyring()
      guard case .absent = read.keyring else { return nil }
      switch try await api.putKeyring(baseVersion: 0, blob: keyring, epoch: read.epoch) {
      case .applied: return key
      case .conflict: return nil
      case .otherEpoch: logAStartBeforeAPut(of: read.epoch)
      }
    }
    throw ServerKeepsStarting()
  }

  /// How often a record is put that the server refuses for a start since the read behind it. One restart costs one more
  /// read and put; a server that starts again under those too is said to have failed.
  private static let mostPutsOfARecord = 2

  private struct ServerKeepsStarting: Error {}

  private func logAStartBeforeAPut(of epoch: String) {
    sessionLog.log(
      "a put of the record wrote nothing: the server was started since the read of epoch \(epoch: epoch), and the record is read again"
    )
  }

  func unlock(with password: Password) async {
    guard case .unlock(let prompt, let keyring, let form) = route, !form.isWorking else { return }
    let generation = routeGeneration
    route = .unlock(prompt, keyring, FormState(isWorking: true))
    do {
      let masterKey = try await runCrypto {
        try NotesCrypto.unwrapKeyring(keyring.blob, password: password)
      }
      guard generation == routeGeneration else { return }
      await keychain.save(masterKey)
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
  private func enterNotes(password: Password?) async {
    let generation = routeGeneration
    var rows: [Note] = []
    var refusedRead: (any Error)?
    var refusedDiscards: [(id: String, error: any Error)] = []
    do {
      rows = try await store.notes()
    } catch {
      refusedRead = error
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
        refusedDiscards.append((note.id, error))
      }
    }
    guard generation == routeGeneration else { return }
    enter(.notes(Session(password: password, notes: shown)))
    if let refusedRead { recordRefusal(.read, refusedRead, routeGeneration) }
    for refused in refusedDiscards {
      recordRefusedDiscard(of: refused.id, refused.error, routeGeneration)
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
      let read = try await api.keyring()
      switch read.keyring {
      case .present(let keyring):
        return .present(keyring, epoch: read.epoch)
      case .absent:
        return .absent
      }
    } catch {
      logFailure(error)
      return .missing(Decisions.missingRecord(readFailed: error))
    }
  }

  private func readSessionRecord() async -> SessionRecord {
    Decisions.sessionRecord(await readRecord(), heldKey: await keychain.read())
  }

  private func checkRecord(under password: Password) async -> Decisions.KeyringCheck {
    let generation = routeGeneration
    let doubted = session?.changeInDoubt
    let keyring: KeyringResponse
    switch await readSessionRecord() {
    case .present(let fetched, _):
      keyring = fetched
    case .serverWithoutTheNotes:
      return .unknown
    case .missing(let answer):
      return Decisions.keyringCheck(answer)
    }
    let answer = await check(keyring, under: password)
    if answer == .opens, let doubted, doubted.password == password {
      endTheDoubt(of: doubted, generation)
    }
    return answer
  }

  /// The record opened under the password of `change` in a read that began after that change had ended.
  private func endTheDoubt(of change: ChangeInDoubt, _ generation: UInt) {
    land(generation) { session in
      if session.changeInDoubt == change { session.changeInDoubt = nil }
    }
  }

  private func check(_ keyring: KeyringResponse, under password: Password) async
    -> Decisions.KeyringCheck
  {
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
      $0.change.unseenEnd = nil
    }
  }

  func closeChangeForm() {
    land(routeGeneration) { $0.change.isShown = false }
  }

  /// A kept commit lands first: its locked notes still open under the password before it, which this change's
  /// current password no longer opens.
  func changePassword(current: Password, new: Password) async {
    guard let session, !session.change.isWorking else { return }
    let generation = routeGeneration
    land(generation) {
      $0.change.isWorking = true
      $0.change.failure = nil
      $0.change.unseenEnd = nil
    }
    let token = UUID()
    let task = Task {
      await self.landKeptCommitAndChange(current: current, new: new, generation)
      if changeAttempt?.token == token { changeAttempt = nil }
    }
    changeAttempt = ChangeAttempt(token: token, task: task)
    await task.value
  }

  private func landKeptCommitAndChange(current: Password, new: Password, _ generation: UInt) async {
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
      await landing.value
      return
    }
    guard let kept = session.keptCommit else { return }
    let landing = Task {
      _ = await self.commit(kept, generation)
      // By the task that is waited for: whoever waits for the landing's end finds none that runs
      land(generation) { $0.commitLanding = nil }
    }
    land(generation) { $0.commitLanding = landing }
    await landing.value
  }

  private func runChange(current: Password, new: Password, _ generation: UInt) async {
    let keyring: KeyringResponse
    switch await readSessionRecord() {
    case .present(let fetched, _):
      keyring = fetched
    case .serverWithoutTheNotes:
      endChangeOnAServerWithoutTheNotes(generation)
      return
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
    let kept = KeptCommit(current: current, new: new, notes: rewrapped)
    // The server may have opened another database while the notes were sealed anew
    guard let epoch = await epochForThePutOrEndTheChange(updated, over: keyring, kept, generation),
      generation == routeGeneration
    else { return }
    isChangeUnanswered = true
    changeAttempt?.hasSentItsRecord = true
    let write = Task {
      await self.sendChange(updated, over: keyring, on: epoch, kept, generation)
      changeWrite = nil
    }
    changeWrite = write
    await write.value
  }

  /// The epoch of one more read of the record, where that finds `keyring`, which the change was made of, standing. Where
  /// it finds anything else the change ends here, and this is nil.
  ///
  /// A put that was refused is asked about here too. The refusal answers one transmission, and the system may have sent
  /// the put before by itself: `updated` standing there is this change, taken.
  private func epochForThePutOrEndTheChange(
    _ updated: Data, over keyring: KeyringResponse, _ kept: KeptCommit, _ generation: UInt
  ) async -> String? {
    switch await readSessionRecord() {
    case .present(let standing, let epoch) where standing == keyring:
      return epoch
    case .present(let standing, _) where standing.blob == updated:
      sessionLog.log("a password change was taken by a put before the one that was refused")
      await commitAndFinish(kept, generation)
    case .present:
      landChange(.beaten, generation)
    case .serverWithoutTheNotes:
      endChangeOnAServerWithoutTheNotes(generation)
    case .missing(let answer):
      landChange(Decisions.changeEnd(answer), generation)
    }
    return nil
  }

  private func endChangeOnAServerWithoutTheNotes(_ generation: UInt) {
    sessionLog.log("a password change ended: the server does not have this device's notes")
    landChange(.serverWithoutTheNotes, generation)
  }

  private func sendChange(
    _ updated: Data, over keyring: KeyringResponse, on epoch: String, _ kept: KeptCommit,
    _ generation: UInt
  ) async {
    var epoch = epoch
    for _ in 1...Self.mostPutsOfARecord {
      let put: PutKeyringOutcome
      do {
        put = try await api.putKeyring(baseVersion: keyring.version, blob: updated, epoch: epoch)
      } catch {
        return await endAChangeWithNoAnswer(error, kept, generation)
      }
      switch put {
      case .applied:
        return await commitAndFinish(kept, generation)
      case .conflict:
        sessionLog.log("a put of the record met another record, and what stands is read")
      case .otherEpoch:
        logAStartBeforeAPut(of: epoch)
      }
      guard let next = await epochForThePutOrEndTheChange(updated, over: keyring, kept, generation)
      else {
        return
      }
      epoch = next
    }
    logFailure(ServerKeepsStarting())
    landChange(.failed(.couldNotChangePassword), generation)
  }

  /// The server may have taken the record all the same: the one that stands tells.
  private func endAChangeWithNoAnswer(
    _ error: any Error, _ kept: KeptCommit, _ generation: UInt
  ) async {
    logFailure(error)
    let check: Decisions.KeyringCheck
    switch await readSessionRecord() {
    case .present(let standing, _):
      check = await self.check(standing, under: kept.new)
    case .serverWithoutTheNotes:
      endChangeOnAServerWithoutTheNotes(generation)
      return
    case .missing(let answer):
      check = Decisions.keyringCheck(answer)
    }
    if let message = Decisions.lostPutFailure(putError: error, keyring: check) {
      landChange(.failed(message), generation)
      return
    }
    await commitAndFinish(kept, generation)
  }

  /// The new password stands once the record took it, though the commit be refused: a kept commit that lands later
  /// leaves the session's password as checks since then left it.
  private func commitAndFinish(_ kept: KeptCommit, _ generation: UInt) async {
    guard landChange(.recordTook(new: kept.new), generation), await commit(kept, generation) else {
      return
    }
    landChange(.finished, generation)
  }

  /// A form closed while its change ran keeps no failure, as the next opening starts clean: the attention line says how
  /// the change ended.
  @discardableResult
  private func landChange(_ end: ChangeEnd, _ generation: UInt) -> Bool {
    let wasUnanswered = isChangeUnanswered
    isChangeUnanswered = false
    if case .recordTook = end { changesTaken &+= 1 }
    let outcome = Decisions.changeOutcome(end)
    guard
      land(
        generation, password: outcome.password,
        { session in
          session.change.isWorking = outcome.isWorking
          if session.change.isShown {
            session.change.failure = outcome.failure
          } else {
            session.change.unseenEnd = Decisions.unseenChangeEnd(outcome)
          }
          session.change.isShown = session.change.isShown && !outcome.closesForm
          switch end {
          case .recordTook, .beaten:
            session.changeInDoubt = nil
          case .failed, .serverWithoutTheNotes:
            if wasUnanswered, let held = session.password {
              session.changeInDoubt = ChangeInDoubt(from: held)
            }
          case .finished:
            break
          }
        })
    else { return false }
    trigger(outcome.sync, generation)
    return true
  }

  /// How many notes a change works on side by side: each takes a derivation or two, a processor core for its whole time.
  private static let notesMovedAtOnce = 4

  /// What `work` makes of each of `ids`, but for the nils, in no set order.
  @discardableResult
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
  private func rewrapLockedNotes(current: Password, new: Password) async throws -> [RewrappedNote] {
    let rewrapped = await moving(try await store.lockedNoteIDs()) { id in
      await self.caught { try await self.rewrap(id, current: current, new: new) }
    }
    return try rewrapped.compactMap { try $0.get() }
  }

  private func rewrap(_ id: String, current: Password, new: Password) async throws -> RewrappedNote?
  {
    guard let blob = try await lockedBlob(of: id) else { return nil }
    let text: String
    if let copy = session?.openCopies[id], copy.lock.blob == blob {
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
    return try rewrapped(id, from: blob, text, under: key)
  }

  private func rewrapped(
    _ id: String, from blob: LockedNote, _ text: String, under key: LockedNoteKey
  ) throws -> RewrappedNote {
    RewrappedNote(
      id: id, oldBlob: blob,
      new: OpenLock(blob: try NotesCrypto.sealLockedNote(text, key: key), key: key))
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
    if !kept.movesItsOwnNotesAlone {
      await settle(others.leftAsTheyWere, movedAlready: others.moved, kept: kept, generation)
    }
    guard generation == routeGeneration else { return false }
    await readList(generation)
    await setUpDetail(generation)
    scheduleSync(generation)
    return true
  }

  /// The commit's write and its landing: the ids of the locked notes it left as they were and of those it moved, or nil
  /// where the store refused it and the session keeps it, or ended.
  private func writeCommit(_ kept: KeptCommit, _ generation: UInt) async -> (
    leftAsTheyWere: [String], moved: [String]
  )? {
    guard generation == routeGeneration else { return nil }
    let written: [Note]
    let others: [String]
    do {
      (written, others) = try await store.rewrapLockedBlobsAnsweringTheOthers(
        kept.notes.map(\.change))
    } catch {
      storeLog.error(
        "commit's rewrapped blobs were refused: \(error)")
      land(generation) { $0.keptCommit = kept }
      return nil
    }
    if !kept.movesItsOwnNotesAlone { haveNotesMoved = true }
    land(generation) { session in
      session.keptCommit = nil
      if session.change.unseenEnd == .failed(.changeNotFinished) { session.change.unseenEnd = nil }
      session.adopt(written, movedBy: kept.notes)
      if written.contains(where: { $0.id == session.selected?.id }) {
        session.endTheLastOpensSentence()
      }
    }
    return (others, written.map(\.id))
  }

  /// Moves the locked notes that the commit left as they were, and each that is there only since: a conflict copy, a note
  /// whose delete was undone.
  private func settle(
    _ others: [String], movedAlready moved: [String], kept: KeptCommit, _ generation: UInt
  ) async {
    var seen = Set(moved)
    var ids = others
    repeat {
      await moving(ids) { id in await self.settle(id, kept: kept, generation) }
      seen.formUnion(ids)
      do {
        ids = try await store.lockedNoteIDs().filter { !seen.contains($0) }
      } catch {
        storeLog.error(
          "a change did not look for the notes locked while it ran: \(error)"
        )
        break
      }
    } while !ids.isEmpty && generation == routeGeneration
  }

  /// Names the note where it stays on the password it was locked with.
  ///
  /// A note that moves while its key is derived is taken once more, from what its row holds by then.
  private func settle(_ id: String, kept: KeptCommit, _ generation: UInt) async {
    var why: LogLine = "its row moved twice while its key was derived"
    do {
      for _ in 1...2 {
        guard let read = try await lockedBlob(of: id), generation == routeGeneration else { return }
        let text: String?
        if session?.openCopies[id]?.lock.blob == read {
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
          guard let current else {
            leftWraps.remove(read.wrap)
            let isStillSo = try await actOrThrow {
              try await self.landOpensAlready(id, on: read, generation)
            }
            guard isStillSo else { continue }
            await setUpDetail(generation)
            return
          }
          text = current
        }
        let key = try await runCrypto {
          try NotesCrypto.makeLockedNoteKey(password: kept.new, toReseal: read)
        }
        let isMoved = try await actOrThrow {
          try await self.writeSettled(id, from: read, text: text, under: key, generation)
        }
        if isMoved {
          await setUpDetail(generation)
          return
        }
      }
    } catch {
      why = "\(error)"
    }
    await nameIfLeft(id, under: kept.new, why)
  }

  /// The end of one settled note that opens under the new password already, on `blob`: nothing is written. False where the
  /// row holds another blob by then, which may open under neither.
  private func landOpensAlready(_ id: String, on blob: LockedNote, _ generation: UInt) async throws
    -> Bool
  {
    guard try await lockedBlob(of: id) == blob else { return false }
    land(generation) { session in
      // An open at work says itself how it ends, and a typed password that is refused needs the prompt's field again
      guard session.selected?.id == id, !session.opening.contains(id) else { return }
      session.endTheLastOpensSentence()
    }
    return true
  }

  /// Names the locked note `id` where it does not open under `password`, by what its row holds now: the row may have moved
  /// to that password since `why` was found.
  private func nameIfLeft(_ id: String, under password: Password, _ why: LogLine) async {
    let listed = session?.notes.first { $0.id == id }?.blob
    let blob: LockedNote?
    do {
      blob = try await lockedBlob(of: id)
    } catch {
      logFailure(error)
      blob = listed
    }
    guard let blob else { return }
    do {
      _ = try await runCrypto { try NotesCrypto.unlockLockedNote(blob, password: password) }
      leftWraps.remove(blob.wrap)
    } catch {
      // The device moved to another server meanwhile, where no note is one that a change left
      guard haveNotesMoved else { return }
      storeLog.error(
        "a change left the locked note \(id: id) on the password it was locked with: \(why)"
      )
      leftWraps.insert(blob.wrap)
    }
  }

  /// A locked note that is there again holds what was locked before it went: a change that moved the notes meanwhile did
  /// not find it.
  private func lookAtTheLockedNoteThatIsBack(_ id: String) {
    look(at: id, "it was not there as the change moved the notes")
  }

  /// The note `id` holds what an edit sealed under `key`. A change moves the key of an open copy with the blob of its note
  /// alone: where a sync had put a newer build's lock in the row by then, what is typed on is sealed under the password from
  /// before. Most edits keep the wrap that the list has of the note, and are not looked at.
  private func lookAtWhatAnEditSealed(_ id: String, under key: LockedNoteKey) {
    guard session?.notes.first(where: { $0.id == id })?.blob?.wrap != key.wrap else { return }
    look(at: id, "it was sealed under a key that the change did not move")
  }

  /// Names the note where it does not open under the session's password, once no change runs. The session's end waits for
  /// the look, which needs the password that the change gave the session.
  private func look(at id: String, _ why: LogLine) {
    guard haveNotesMoved else { return }
    let look = UUID()
    looksAtLockedNotes[look] = beside {
      await self.waitForTheChange()
      if let password = self.session?.password {
        await self.nameIfLeft(id, under: password, why)
      } else {
        storeLog.error(
          "the session holds no password that would tell whether a change left note \(id: id): \(why)"
        )
      }
      self.looksAtLockedNotes[look] = nil
    }
  }

  /// The write of one settled note and its landing. `text` is nil for a note that was open: it is sealed from what its
  /// open copy holds by now, after the edits before this turn. False where the row holds another blob by then.
  private func writeSettled(
    _ id: String, from blob: LockedNote, text: String?, under key: LockedNoteKey,
    _ generation: UInt
  ) async throws -> Bool {
    let copy = text == nil ? session?.openCopies[id] : nil
    guard let text = text ?? copy?.text else { return false }
    let change = try rewrapped(id, from: copy?.lock.blob ?? blob, text, under: key)
    let written = try await store.rewrapLockedBlobs([change.change])
    land(generation) { session in
      session.adopt(written, movedBy: [change])
      if session.selected?.id == id, !written.isEmpty { session.endTheLastOpensSentence() }
    }
    return !written.isEmpty
  }

  // MARK: The list, selection, edits

  /// Selects `id` at once. The note left is discarded and the detail read as an act, after the acts before it.
  func select(_ id: String?) {
    guard let session, session.selected?.id != id else { return }
    editor?.finishComposing()
    let generation = routeGeneration
    let left = session.selected?.id
    land(generation) { session in
      session.select(id)
      session.endWhatThePressesBeforeLeftSaid(selecting: id)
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
    land(generation) { session in
      session.search = ""
      session.endWhatThePressesBeforeLeftSaid()
    }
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
    logRefusal(attempt, error)
    land(generation) { $0.refuse(attempt) }
  }

  private func recordRefusedDiscard(of id: String, _ error: any Error, _ generation: UInt) {
    logRefusal(.discard, error)
    land(generation) { $0.refuseDiscard(of: id) }
  }

  private func logRefusal(_ attempt: StoreRefusal, _ error: any Error) {
    storeLog.error(
      "the store refused the \(attempt.nameInTheLog): \(error)"
    )
  }

  private func endRefusal(of attempt: StoreRefusal, _ generation: UInt) {
    land(generation) { $0.endRefusal(of: attempt) }
  }

  /// True when an empty note was discarded.
  private func discard(_ id: String, _ generation: UInt) async -> Bool {
    do {
      guard try await store.discardEmptyNote(id: id, now: now()) else { return false }
      endRefusal(of: .discard, generation)
      return true
    } catch {
      recordRefusedDiscard(of: id, error, generation)
      return false
    }
  }

  /// Runs an act once the acts asked for before it ended, so the store hears them in the order made: a Task started
  /// for each reaches it in no set order (two started one after the other were seen reversed). Every act is run: a
  /// session ends only once no act is left (`loseSession`), and an edit typed after that is written all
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

  /// Runs `work` beside the acts, a look at a note or at the record, an open or a sync: it can wait for a derivation, for the
  /// server, or for a password change that has acts of its own to run.
  @discardableResult
  private func beside(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
    besideTheActsLeft += 1
    return Task {
      await work()
      besideTheActsLeft -= 1
    }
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

  /// Returns once no act is left, nor a delete between two: one asked for while this waited is waited for too.
  func settled() async {
    while hasActsLeft {
      await deletesBetweenTwoActs.first?.look?.task.value
      await lastAct?.value
    }
  }

  private var hasActsLeft: Bool { actsLeft > 0 || !deletesBetweenTwoActs.isEmpty }

  private var deletesBetweenTwoActs: [PressedDelete] {
    session?.pressedDeletes.filter { $0.look != nil } ?? []
  }

  /// Ends an input method's composing and begins the wait a quit needs before the program ends, which gives up after
  /// `waits.quit`; nil when nothing is left to write.
  func finishWritingBeforeQuit() -> Task<Void, Never>? {
    editor?.finishComposing()
    guard isWriting else { return nil }
    let began = timeGoneBy()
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
    runAfter(waits.quit) { end.yield(false) }
    return Task {
      for await isInTime in ends {
        guard isInTime else { return logUnwritten("the app quits", waitedSince: began) }
        // Words begun while this waited
        editor?.finishComposing()
        guard isWriting else { return }
        waitForTheWrites()
      }
    }
  }

  /// iOS stops an app that has left the screen after some seconds, and can end it then without a word: the time to write
  /// is asked for as the app leaves, and given back once nothing is left.
  ///
  /// A change is waited for from its press, before it has sent anything: with the wait over it could send its record and
  /// be stopped before the locked notes are moved.
  func finishWritingOutOfSight(_ askForTime: AskForTime) {
    guard isWriting || changeAttempt != nil, givesTimeBack == nil else { return }
    let began = timeGoneBy()
    givesTimeBack = askForTime { [weak self] in
      self?.logUnwritten("iOS stops the app", waitedSince: began)
      self?.giveTimeBack()
    }
    Task {
      while isWriting || changeAttempt != nil {
        await settled()
        await lockPresses.values.first?.task.value
        await waitForTheChange()
        await changeAttempt?.task.value
      }
      giveTimeBack()
    }
  }

  private func giveTimeBack() {
    givesTimeBack?()
    givesTimeBack = nil
  }

  /// Whether something the person did is still to be written: an act, a delete between two, the seal of a Lock press, which
  /// is no act until the record is read and the key derived, or a password change that the server may have taken.
  private var isWriting: Bool {
    hasActsLeft || !lockPresses.isEmpty || isMovingNotes
  }

  /// Ended before each locked note is moved or named, the change would leave notes on the old password with no word of it.
  private var isMovingNotes: Bool {
    changeWrite != nil || session?.commitLanding != nil
  }

  private func waitForTheChange() async {
    await changeWrite?.value
    await session?.commitLanding?.value
  }

  /// Names all that `isWriting` waits for, and a password change that has sent nothing yet, which iOS's time is held for.
  private func logUnwritten(_ whatHappens: LogLine, waitedSince began: Duration) {
    let waited = timeGoneBy() - began
    let unwritten = editsToWrite
    let unlocked = lockPresses.values.filter { !$0.hasEnded }.map(\.noteID)
    // One that ended is there still only while the store clears its files of the text it sealed (`startSeal`)
    let uncleared = lockPresses.values.filter(\.hasEnded).map(\.noteID)
    let undeleted = deletesBetweenTwoActs.map(\.noteID)
    storeLog.error(
      "\(whatHappens) over what did not end in time: waited \(waited); acts left: \(self.actsLeft); the notes whose typing was not written: \(ids: unwritten); the notes whose lock was not written: \(ids: unlocked); the notes that are locked and whose former text may still be in the store's files: \(ids: uncleared); the notes whose delete still looked at another device's lock: \(ids: undeleted); a password change was still moving the locked notes: \(self.isMovingNotes); a password change was asked for and had sent nothing yet: \(self.changeAttempt?.hasSentItsRecord == false)"
    )
  }

  /// An edit typed: shown at once over the row's text or the open copy's, and written as an act.
  ///
  /// `shown` is the text the editor held before the edit, which the list may have left behind already: a read lands in
  /// the model before the editor shows it.
  func editTyped(id: String, in note: EditedNote, from shown: String, to text: String) {
    // A key can reach the editor of a session that has just ended, before the next update takes its view away. The note
    // takes it still, by the act below, but for one deleted by then: the run of a locked one holds its key.
    let run: EditRun
    var isIntoLock = false
    switch note {
    case .plain:
      run = session?.typing[id]?.run ?? EditRun(over: shown)
    case .openLocked(let given):
      (run, isIntoLock) = (given, true)
    }
    run.begin()
    land(routeGeneration) { $0.type(text, into: id, in: run) }
    editsToWrite.append(id)
    act { [isIntoLock] in
      await self.saveEdit(id: id, to: text, intoLock: isIntoLock, in: run)
    }
  }

  private func saveEdit(id: String, to text: String, intoLock: Bool, in run: EditRun) async {
    let generation = routeGeneration
    // By the turn and not as it was typed: the landing of a lock asks the editor for the last words itself
    let intoLock = intoLock || run.isSealedHere
    let answer: EditAnswer
    do {
      defer { endEditToWrite(of: id) }
      answer = try await store.writeEdit(
        id: id, try typed(text, into: id, intoLock: intoLock, in: run), typedOver: run.held,
        bringsBack: session?.deletedHere.contains(id) == false, now: now(),
        timeZone: calendar.timeZone)
    } catch {
      logUnwrittenEdit(of: id, "the store refused it: \(error)")
      run.endUnwritten()
      land(generation) { session in
        session.refuseEdit(of: id, to: text, in: run)
        session.dropRefusedTypingIfLeft(of: id)
      }
      return
    }
    var isWritten = true
    switch answer {
    case .broughtBack(let row, _):
      if row.isLocked { lookAtTheLockedNoteThatIsBack(id) }
    case .written(_, under: let key?, _):
      lookAtWhatAnEditSealed(id, under: key)
    case .keptInCopy(id: let copy, beside: _):
      if intoLock, let key = run.key { lookAtWhatAnEditSealed(copy, under: key) }
    case .written(_, under: nil, _), .notWritten:
      break
    }
    switch answer {
    case .written(let row, let key, _), .broughtBack(let row, let key):
      let replaced: Content? =
        if case .written(_, _, replacedIn: nil) = answer { run.held } else { nil }
      run.end(storing: row.content, under: key)
      land(generation) { session in
        session.showWrittenEdit(of: id, Shown(row.content, reading: text))
        session.takeEdit(of: id, in: run)
        if let key { session.takeLockedEdit(row, text, over: replaced, under: key, in: run) }
      }
    case .keptInCopy(id: let copy, beside: let locked):
      run.end(storing: .text(text))
      land(generation) {
        $0.takeEdit(of: id, intoTheCopy: copy, beside: locked, intoLock: intoLock, in: run)
      }
      await moveDeletes(ofTypedCopy: copy, generation)
    case .notWritten(let reason):
      let found: LogLine = reason == .locked ? "locked" : "deleted"
      logUnwrittenEdit(
        of: id,
        text.isEmpty
          ? "it left no text, and the note was \(found) by then" : "the note was \(found)")
      run.endUnwritten()
      isWritten = false
      if intoLock { land(generation) { $0.closeCopy(id) } }
    }
    land(generation) { $0.dropRefusedTypingIfLeft(of: id) }
    await readList(generation)
    await setUpDetail(generation)
    if isWritten { scheduleSync(generation) }
  }

  /// A delete of the copy that waits was pressed after this edit, which wrote the copy anew.
  private func moveDeletes(ofTypedCopy id: String, _ generation: UInt) async {
    guard session?.pressedDeletes.contains(where: { $0.noteID == id }) == true else { return }
    do {
      guard let copy = try await store.note(id: id) else { return }
      land(generation) { $0.moveDeletes(of: id, to: Shown(copy.content)) }
    } catch {
      logFailure(error)
    }
  }

  private func typed(_ text: String, into id: String, intoLock: Bool, in run: EditRun) throws
    -> TypedText
  {
    guard intoLock else { return .plain(text) }
    guard let key = run.key else {
      stopTheProgram("an edit was typed into the open locked note \(id: id) with no key of it")
    }
    return .openLocked(text, under: key, open: session?.openCopies[id]?.lock)
  }

  private func endEditToWrite(of id: String) {
    guard let written = editsToWrite.firstIndex(of: id) else {
      stopTheProgram("the write of an edit of note \(id: id) ended that was never asked for")
    }
    editsToWrite.remove(at: written)
  }

  /// Says why nothing holds what was typed into `id`: never the text.
  private func logUnwrittenEdit(of id: String, _ why: LogLine) {
    storeLog.error(
      "an edit of note \(id: id) was not written: \(why)")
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
      land(generation) { $0.seal = .pressing(noteID: note.id) }
      act { self.closeOpenNote(note.id, generation) }
    case .sheet:
      land(generation) { $0.seal = .sheet(LockSheet(noteID: note.id)) }
    case .sealWithVerified(let password):
      land(generation) { $0.seal = .pressing(noteID: note.id) }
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

  /// A sheet cancelled after a failed try is a press that failed: over another device's lock its sentence says where the
  /// typed text stands, as the sheet did not.
  func lockSheetDismissed() {
    guard case .sheet(let sheet) = session?.seal, !sheet.isWorking else { return }
    let generation = routeGeneration
    land(generation) { $0.seal = nil }
    guard sheet.hasFailed else { return }
    // An act: an edit typed before the sheet can still be to write, and makes the copy
    act {
      guard let locked = await self.noteLockedBesideItsPlainTyping(sheet.noteID) else { return }
      self.land(generation) { session in
        session.showFoundLocked(locked)
        guard session.seal == nil, session.selected?.id == sheet.noteID else { return }
        session.seal = .refused(noteID: sheet.noteID, failure: .lockedElsewhereFirst)
        session.showAnotherDevicesLock(of: sheet.noteID)
      }
      await self.readList(generation)
      await self.setUpDetail(generation)
    }
  }

  func submitLockSheet(noteID: String, password: Password) async {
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
    let before = changesTaken
    let doubted = session?.changeInDoubt
    let keyring: KeyringResponse
    switch await readSessionRecord() {
    case .present(let fetched, _):
      keyring = fetched
    case .serverWithoutTheNotes:
      sessionLog.log(
        "the lock of note \(id: id) ended before its seal: the server does not have this device's notes"
      )
      await endBeforeTheSeal(
        .serverWithoutTheNotes, of: id, with: password, askedAt: before, generation)
      return false
    case .missing(let answer):
      await endBeforeTheSeal(
        Decisions.sealEnd(answer), of: id, with: password, askedAt: before, generation)
      return false
    }
    do {
      _ = try await runCrypto {
        try NotesCrypto.unwrapKeyring(keyring.blob, password: password.value)
      }
    } catch {
      logFailure(error)
      await endBeforeTheSeal(
        Decisions.sealEnd(verificationFailed: error), of: id, with: password, askedAt: before,
        generation)
      return false
    }
    if let doubted, doubted.password == password.value { endTheDoubt(of: doubted, generation) }
    let key: LockedNoteKey
    do {
      key = try await runCrypto { try NotesCrypto.makeLockedNoteKey(password: password.value) }
    } catch {
      logFailure(error)
      await endBeforeTheSeal(.failed, of: id, with: password, askedAt: before, generation)
      return false
    }
    while generation == routeGeneration {
      // An act of its own, asked for only now: the acts after the press do not wait for the server and the derivations
      let turn = await act {
        await self.writeSeal(of: id, under: key, with: password, generation)
      }
      .value
      // Asked for again behind an edit that waits. The editor is held by its next update after the press, so this ends
      if let turn { return turn }
    }
    return false
  }

  /// The end of a press that comes to no seal, at a turn behind the edits typed before the editor was held: one of them can
  /// make the plain copy that the press's sentence tells of.
  ///
  /// The record was asked for as `before` changes were taken. A refusal that may be for a change of this device's own ends the press
  /// with no word of another device, which is said once that change has ended.
  private func endBeforeTheSeal(
    _ end: SealEnd, of id: String, with password: KeyPassword, askedAt before: UInt,
    _ generation: UInt
  ) async {
    while generation == routeGeneration {
      let isLanded = await act {
        self.finishComposing(in: id)
        if self.hasWaitingEdit(of: id) { return false }
        guard end == .refused, case .session(let pressed) = password,
          self.isChangeUnanswered || self.changesTaken != before
            || self.session?.changeInDoubt?.password == pressed
            || self.holdsAnotherPassword(than: pressed)
        else {
          await self.landSeal(end, of: id, with: password, generation)
          return true
        }
        await self.landSeal(.failed, of: id, with: password, generation)
        self.landTheRecordsRefusal(of: pressed, askedAt: before, generation) {
          $0.sayAnotherDeviceWasFirst(ofThePressOn: id)
        }
        return true
      }
      .value
      if isLanded { return }
    }
  }

  /// Whether a note was sealed. Nil, with nothing written, where an edit typed before the editor was held waits behind this
  /// turn.
  private func writeSeal(
    of id: String, under key: LockedNoteKey, with password: KeyPassword, _ generation: UInt
  ) async -> Bool? {
    guard let session else { return false }
    finishComposing(in: id)
    if hasWaitingEdit(of: id) { return nil }
    guard Decisions.sealsUnder(password, held: session.password) else {
      let why: LogLine =
        switch password {
        case .session: "the session no longer holds the password it was pressed with"
        case .typed: "the session holds another password than the one typed"
        }
      sessionLog.error(
        "the lock of note \(id: id) ended before its seal: \(why)")
      await landSeal(.failed, of: id, with: password, generation)
      return false
    }
    do {
      let answer = try await store.sealPlainNote(id: id, now: now()) { text in
        try NotesCrypto.sealLockedNote(text, key: key)
      }
      switch answer {
      case .sealed(let row, let text, let locked):
        await landSeal(
          .sealed, sealed: SealedNote(row: row, text: text, key: key), foundLocked: locked, of: id,
          with: password, generation)
        return true
      case .nothingToSeal(let locked):
        await landSeal(.gone, foundLocked: locked, of: id, with: password, generation)
        return false
      }
    } catch {
      logFailure(error)
      await landSeal(.failed, of: id, with: password, generation)
      return false
    }
  }

  /// `id` is the note of the press, `sealed` what its seal left, and `foundLocked` the note's own row where another
  /// device had locked it: then `sealed` is the copy that holds what was typed into it here, nil where none stands plain.
  ///
  /// The press ends in the landing that shows its note locked, by this device or another: an editor given back over the
  /// note's plain text takes keys, and a read of the list after the seal can be refused or superseded.
  private func landSeal(
    _ end: SealEnd, sealed: SealedNote? = nil, foundLocked: Note? = nil, of id: String,
    with password: KeyPassword, _ generation: UInt
  ) async {
    var (end, foundLocked) = (end, foundLocked)
    // A lock sheet stands with the failure's own sentence, and its next try locks the copy
    if case .session = password, Decisions.canStandOverAnotherLock(end),
      let locked = await noteLockedBesideItsPlainTyping(id)
    {
      (end, foundLocked) = (.failedOverAnotherLock, locked)
    }
    guard generation == routeGeneration else { return }
    let outcome = Decisions.sealOutcome(
      end, of: id, password: password, selectedID: selectedNoteID)
    if end == .failedOverAnotherLock {
      storeLog.error(
        "a Lock press on note \(id: id) found it locked by another device, and did not lock the copy of what was typed into it here"
      )
    } else if foundLocked != nil {
      let locked: LogLine =
        sealed.map { "the copy \(id: $0.row.id) of what was typed into it here is locked" }
        ?? "nothing typed into it here stands plain"
      storeLog.log(
        "a Lock press on note \(id: id) found it locked by another device: \(locked)"
      )
    }
    guard
      land(
        generation, password: outcome.password,
        { session in
          if let foundLocked { session.showFoundLocked(foundLocked) }
          if let sealed {
            session.adopt(sealed: sealed.row, from: sealed.text, under: sealed.key)
          }
          session.seal = outcome.seal
          if end == .failedOverAnotherLock { session.showAnotherDevicesLock(of: id) }
        })
    else { return }
    // Issued in the same turn: a read issued before the seal was written, which holds the plain row, lands nothing
    await readList(generation)
    await setUpDetail(generation)
    trigger(outcome.sync, generation)
  }

  /// A read that fails says nothing of the note, and the press keeps the sentence it has.
  private func noteLockedBesideItsPlainTyping(_ id: String) async -> Note? {
    do {
      return try await store.noteLockedBesideItsPlainTyping(id: id)
    } catch {
      logFailure(error)
      return nil
    }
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
    beside {
      await self.finishOpen(
        note.id, from: blob, with: .session(password), held: password, byItself: true, generation)
    }
  }

  func openLockedNote(id: String, password: Password) async {
    let generation = routeGeneration
    let held = session?.password
    guard let blob = await beginOpen(id, generation) else { return }
    await finishOpen(
      id, from: blob, with: .typed(password), held: held, byItself: false, generation)
  }

  func openLockedNote(id: String) async {
    let generation = routeGeneration
    guard let password = session?.password, let blob = await beginOpen(id, generation) else {
      return
    }
    await finishOpen(
      id, from: blob, with: .session(password), held: password, byItself: false, generation)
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

  /// How one try of an open ended, at its turn.
  private enum OpenTurn {
    /// The note is open.
    case opened
    /// Another end has landed, or the session is gone.
    case ended
    /// The row, or the session's password, is another one than the try was made with.
    case moved(to: LockedNote)
    /// The note refused the password, and the end is to be found.
    case refused
  }

  /// Derives from the row's blob and comes to the row again at its turn. A row or a session's password that moved meanwhile,
  /// by a password change of this device say, is tried once more: under the password the session holds by then, and under
  /// the typed one where the note refuses that. A row that moves again ends the open with a sentence, and the Unlock under
  /// it tries again.
  ///
  /// `heldBefore` is the session's password as it was before the row was read. An open that began `byItself`, over another
  /// device's lock, ends where the row has the last words of the note that this device had just locked.
  private func finishOpen(
    _ id: String, from first: LockedNote, with given: KeyPassword, held heldBefore: Password?,
    byItself: Bool, _ generation: UInt
  ) async {
    var blob = first
    var password = given
    var held = heldBefore
    var hasMoved = false
    while true {
      var turn = await tryToOpen(
        id, from: blob, with: password, given: given, held: held, generation)
      if case .refused = turn, password == given {
        guard let end = await refusal(ofTyped: password.value, generation) else { return }
        // The look at the record ran beside the acts, and a change can have moved the note meanwhile
        turn = await act { [blob, held] in
          await self.landRefusal(end, of: id, from: blob, held: held, generation)
        }
        .value
      }
      switch turn {
      case .opened:
        if case .typed(let typed) = password { await adoptIfRecordTakes(typed, generation) }
        return
      case .ended:
        return
      case .moved(let to):
        if byItself, isSealedHere(id) { return landOpen(.lockedHere, of: id, generation) }
        // A change gives the session its password before its commit moves the row, whose move is then still to come
        if to != blob {
          guard !hasMoved else { return landOpen(.moved, of: id, generation) }
          hasMoved = true
        }
        blob = to
        held = session?.password
        password = held.map(KeyPassword.session) ?? given
      case .refused:
        password = given
      }
    }
  }

  private func tryToOpen(
    _ id: String, from blob: LockedNote, with password: KeyPassword, given: KeyPassword,
    held: Password?, _ generation: UInt
  ) async -> OpenTurn {
    let opened = await caught {
      try await self.runCrypto {
        try NotesCrypto.unlockLockedNote(blob, password: password.value)
      }
    }
    guard case .typed(let typed) = password, case .success(let (text, key)) = opened,
      let current = session?.password, current != typed
    else {
      return await act {
        await self.landTry(
          opened, of: id, from: blob, with: password, given: given, held: held, generation)
      }
      .value
    }
    let before = changesTaken
    let keyring = await checkRecord(under: current)
    if keyring == .refuses {
      landTheRecordsRefusal(of: current, askedAt: before, generation)
    }
    let change =
      keyring == .opens
      ? await moveOfAnOpenedNote(id, OpenLock(blob: blob, key: key), text, to: current) : nil
    return await act {
      if let change,
        let moved = await self.writeMove(change, to: current, opening: text, generation)
      {
        return moved
      }
      return await self.landTry(
        opened, of: id, from: blob, with: password, given: given, held: current, generation)
    }
    .value
  }

  /// One try of an open, at its turn: its look at the row and its landing, with no write of a password change in between. A
  /// copy shown of a blob that a change had moved would take what is typed next back to the old password.
  private func landTry(
    _ opened: Result<(text: String, key: LockedNoteKey), any Error>, of id: String,
    from blob: LockedNote, with password: KeyPassword, given: KeyPassword, held: Password?,
    _ generation: UInt
  ) async -> OpenTurn {
    if let turn = await landTheTurnFromElsewhere(id, than: blob, generation) { return turn }
    switch opened {
    case .success(let (text, key)):
      // Open under the password from before a change, the note is moved or named by the change's own commit or settle
      if password.value != held, holdsAnotherPassword(than: held) { return .moved(to: blob) }
      land(generation) { $0.show(text, openedAs: OpenLock(blob: blob, key: key), for: id) }
      landOpen(.opened, of: id, generation)
      return .opened
    case .failure(let error):
      logFailure(error)
      let end = Decisions.openEnd(refusedBy: error)
      guard end == .wrongPassword else {
        landOpen(end, of: id, generation)
        return .ended
      }
      guard case .session(let tried) = password, case .session = given else { return .refused }
      if holdsAnotherPassword(than: tried) { return .moved(to: blob) }
      landOpen(.refused(adopting: nil), of: id, generation)
      // Beside the prompt that stands by now, since opening needs no server
      beside { await self.checkStaleness(of: tried, refusedBy: id, generation) }
      return .ended
    }
  }

  /// The end of an open whose typed password the note refused, at its turn.
  private func landRefusal(
    _ end: OpenEnd, of id: String, from blob: LockedNote, held: Password?, _ generation: UInt
  ) async -> OpenTurn {
    if let turn = await landTheTurnFromElsewhere(id, than: blob, generation) { return turn }
    if holdsAnotherPassword(than: held) { return .moved(to: blob) }
    landOpen(end, of: id, generation)
    return .ended
  }

  private func holdsAnotherPassword(than password: Password?) -> Bool {
    guard let held = session?.password else { return false }
    return held != password
  }

  /// The record refused `password`, the session's, in a read asked for as `before` changes were taken: it is dropped where the session
  /// holds it still. `sayWhoseChange` lands with that where the refusal is another device's change for certain.
  ///
  /// The refusal may be for a change of this device's own, which the server can have taken before the device has its answer,
  /// so one that is unanswered is waited for. One that the record took says how the record stands now, and nothing is
  /// dropped, as the refused password may be the new one. One that another device was before has dropped the session's
  /// password by itself. One that ended in doubt leaves the refused password there, which goes with no word of whose change
  /// it was, as nobody knows.
  private func landTheRecordsRefusal(
    of password: Password, askedAt before: UInt, _ generation: UInt,
    _ sayWhoseChange: @escaping (inout Session) -> Void = { _ in }
  ) {
    if isChangeUnanswered {
      beside {
        await self.waitForTheChange()
        self.landTheRecordsRefusal(of: password, askedAt: before, generation, sayWhoseChange)
      }
      return
    }
    guard changesTaken == before else { return }
    let isAnotherDevices = session?.changeInDoubt?.password != password
    land(generation, password: Decisions.passwordAfterCheck(.refuses, of: .session(password))) {
      if isAnotherDevices { sayWhoseChange(&$0) }
    }
  }

  /// What a try of an open finds at its turn that is not its own: the session gone, or the row gone, unreadable or on
  /// another blob than `blob`. An end of the open's is landed here. Nil where the row is as it was read.
  private func landTheTurnFromElsewhere(
    _ id: String, than blob: LockedNote, _ generation: UInt
  ) async -> OpenTurn? {
    guard generation == routeGeneration else { return .ended }
    let stored: LockedNote?
    do {
      stored = try await lockedBlob(of: id)
    } catch {
      logFailure(error)
      landOpen(.rowUnreadable, of: id, generation)
      return .ended
    }
    guard let stored else {
      landOpen(.gone, of: id, generation)
      return .ended
    }
    return stored == blob ? nil : .moved(to: stored)
  }

  /// How an open the note refused ends, or nil once the session ended.
  ///
  /// A typed password the note refuses may be the account's current one on a note locked with an earlier one.
  private func refusal(ofTyped typed: Password, _ generation: UInt) async -> OpenEnd? {
    let keyring: Decisions.KeyringCheck =
      typed == session?.password ? .opens : await checkRecord(under: typed)
    guard generation == routeGeneration else { return nil }
    return Decisions.typedOpenRefusal(keyring: keyring, typed: typed)
  }

  /// Beside the prompt of a note that the session's password did not open: whether the record refuses it too.
  private func checkStaleness(of password: Password, refusedBy id: String, _ generation: UInt) async
  {
    let before = changesTaken
    guard await checkRecord(under: password) == .refuses else { return }
    sessionLog.log(
      "the record refuses the password that did not open note \(id: id)")
    landTheRecordsRefusal(of: password, askedAt: before, generation) { session in
      guard session.password == nil, session.selected?.id == id,
        session.selected?.locked?.failure == .lockedWithAnotherPassword
      else { return }
      session.selected?.locked?.failure = .changedElsewhere
    }
  }

  /// A password that opens one note is the account's only if the record opens under it too: a left note's old
  /// password adopted would have the next Lock say the password was changed on another device.
  private func adoptIfRecordTakes(_ typed: Password, _ generation: UInt) async {
    guard session?.password == nil else { return }
    let check = await checkRecord(under: typed)
    land(generation, password: Decisions.passwordAfterCheck(check, of: .typed(typed)))
  }

  /// Sealed again under the session's password, a note a change left behind stops being left. The record opened under that
  /// password just now: another device may have changed it, and the note would go to a password that is no longer the
  /// account's.
  ///
  /// Nil where the seal fails: the note then opens on the blob it has.
  private func moveOfAnOpenedNote(
    _ id: String, _ lock: OpenLock, _ text: String, to password: Password
  ) async -> RewrappedNote? {
    do {
      let key = try await runCrypto {
        try NotesCrypto.makeLockedNoteKey(password: password, toReseal: lock.blob)
      }
      return try rewrapped(id, from: lock.blob, text, under: key)
    } catch {
      logFailure(error)
      return nil
    }
  }

  /// The write of a note moved to `password`, the session's, as it is opened, and its landing: the note is open from here
  /// on, and can be locked again. Nil, with nothing written, where the note is to open on the blob it has, or on none.
  private func writeMove(
    _ change: RewrappedNote, to password: Password, opening text: String, _ generation: UInt
  ) async -> OpenTurn? {
    guard generation == routeGeneration, let held = session?.password else { return nil }
    // A change took the record to another password since the look at it, and has looked for the notes left on an old one
    guard held == password else { return .moved(to: change.oldBlob) }
    let written: [Note]
    do {
      written = try await store.rewrapLockedBlobs([change.change])
    } catch {
      logFailure(error)
      return nil
    }
    guard !written.isEmpty else { return nil }
    land(generation) { session in
      session.adopt(written, movedBy: [change])
      session.show(text, openedAs: change.new, for: change.id)
    }
    landOpen(.opened, of: change.id, generation)
    scheduleSync(generation)
    return .opened
  }

  private func lockedBlob(of id: String) async throws -> LockedNote? {
    guard let row = try await store.note(id: id), row.isLocked else { return nil }
    return row.blob
  }

  private func landOpen(_ end: OpenEnd, of id: String, _ generation: UInt) {
    if end != .opened {
      sessionLog.log(
        "the open of note \(id: id) ended \(end.nameInTheLog)"
      )
    }
    let selectedHere = session?.selected?.id == id
    let outcome = Decisions.openOutcome(
      end, standing: selectedHere ? session?.selected?.locked : nil)
    land(generation, password: outcome.password) { session in
      session.opening.remove(id)
      if selectedHere { session.selected?.locked = outcome.locked }
      if case .refused = end { session.showAnotherDevicesLock(of: id) }
    }
  }

  // MARK: Delete and undo

  /// Deletes `row` as an act, after the edits before it: the words its editor still composes are asked for first, so an
  /// undo of the delete brings them back with the rest.
  func pressDelete(_ row: Note) {
    if selectedNoteID == row.id { editor?.finishComposing() }
    guard let pressed = beginDelete(of: row) else { return }
    act { await self.delete(row, pressed) }
  }

  func pressDeleteOfTheSelectedNote() {
    guard let note = noteToDeleteByTheMenu else { return }
    pressDelete(note)
  }

  private func beginDelete(of row: Note) -> UUID? {
    var pressed: UUID?
    land(routeGeneration) { pressed = $0.pressDelete(of: row) }
    return pressed
  }

  private func delete(_ row: Note, _ token: UUID) async {
    guard let pressed = session?.pressedDelete(token) else { return }
    await delete(row, pressed, holding: pressed.shown.content, routeGeneration)
  }

  /// Another device's lock of the text that the screen showed last of the note is no change of it, and is deleted where
  /// the session's password opens it: nothing else here can say what it holds. It is opened between two acts, as a
  /// derivation in one would hold up what is typed.
  private func lookIntoTheLock(
    of note: Note, _ row: Note, _ pressed: PressedDelete, _ generation: UInt
  ) -> Bool {
    guard pressed.look == nil, let blob = note.blob, let shownText = pressed.shown.text,
      let password = pressed.password
    else { return false }
    let task = Task {
      let holdsTheShownText = await holds(blob, shownText, under: password)
      act {
        guard let pressed = self.session?.pressedDelete(pressed.token), let look = pressed.look
        else { return }
        // Of the text that was shown, what was typed behind the press goes with it; else it goes on with the note
        if !holdsTheShownText, look.isTypedOn {
          self.land(generation) { _ = $0.takePressedDelete(pressed.token) }
          storeLog.log(
            "note \(id: row.id) was not deleted: another device's lock in it does not hold what the screen showed, and something was typed into the note since the press"
          )
          return
        }
        await self.delete(
          row, pressed, holding: holdsTheShownText ? look.found : pressed.shown.content, generation)
      }
    }
    land(generation) {
      $0.pressedDelete(
        pressed.token, looks: LookIntoALock(found: ContentDigest(note.content), task: task))
    }
    return true
  }

  private func holds(_ blob: LockedNote, _ text: SHA256.Digest, under password: Password) async
    -> Bool
  {
    do {
      return try await runCrypto {
        try ContentDigest.digest(of: NotesCrypto.unlockLockedNote(blob, password: password).text)
          == text
      }
    } catch {
      logFailure(error)
      return false
    }
  }

  /// Deletes the note where the store holds `shown` of it. The store is given the content that it holds then, and looks
  /// once more in its transaction.
  private func delete(_ id: String, holding shown: ContentDigest) async throws -> DeleteAnswer {
    guard let note = try await store.note(id: id) else { return .notThere }
    guard ContentDigest(note.content) == shown else { return .changed(note) }
    return try await store.deleteNote(id: id, shown: note.content, now: now())
  }

  private func delete(
    _ row: Note, _ pressed: PressedDelete, holding shown: ContentDigest, _ generation: UInt
  ) async {
    guard let session else { return }
    let neighbor =
      idiom == .mac
      ? Decisions.selectionAfterDelete(
        deletedID: row.id, in: visibleNotes.map(\.id), selectedID: session.selected?.id)
      : nil
    let answer: DeleteAnswer
    do {
      answer = try await delete(row.id, holding: shown)
    } catch {
      land(generation) { _ = $0.takePressedDelete(pressed.token) }
      recordRefusal(.delete, error, generation)
      return
    }
    if case .changed(let note) = answer,
      lookIntoTheLock(of: note, row, pressed, generation)
    {
      return
    }
    land(generation) { _ = $0.takePressedDelete(pressed.token) }
    endRefusal(of: .delete, generation)
    let deleted: DeletedNote
    switch answer {
    case .changed(let note):
      storeLog.log(
        "note \(id: row.id) was not deleted: it holds another content than the screen showed"
      )
      // One that the store took stands there too, until a read of the list lands
      if let typed = self.session?.typing[row.id], typed.isRefused, typed.run.waiting == 0 {
        logUnwrittenEdit(
          of: row.id, "the store had refused it, and its note was then to be deleted")
      }
      land(generation) { $0.showChangedBeforeDelete(note) }
      await readList(generation)
      await setUpDetail(generation)
      return
    case .notThere:
      // Before the list is read, which takes a note that is there out again
      land(generation) { $0.noteDeletedHere(row.id) }
      await readList(generation)
      await setUpDetail(generation)
      return
    case .deleted(let note):
      land(generation) { $0.noteDeletedHere(row.id) }
      deleted = note
    }
    let clearedSelection = selectedNoteID == row.id
    // The store deleted the content that `shown` is the digest of, and no other
    let isLocked = if case .locked = shown { true } else { false }
    let offer = UndoOffer(
      note: deleted, isOfALockedNote: isLocked, clearedSelection: clearedSelection)
    land(generation) { $0.undoOffer = offer }
    endUndoOffer(offer, after: waits.undoOffer, generation)
    land(generation) { $0.closeCopy(row.id) }
    await readList(generation)
    await setUpDetail(generation)
    // The person can have chosen a note, or left this one, as the list was read
    if clearedSelection, generation == routeGeneration, selectedNoteID == row.id {
      select(neighbor)
    }
    scheduleSync(generation)
  }

  private func endUndoOffer(_ offer: UndoOffer, after wait: Duration, _ generation: UInt) {
    runAfter(wait) { [weak self] in
      self?.land(generation) { session in
        guard session.undoOffer?.token == offer.token else { return }
        session.undoOffer = nil
      }
    }
  }

  /// The offer ends as Undo is pressed, so that a second press brings nothing back once more, and its timer, which can end
  /// while the act waits for its turn, takes nothing from it.
  func undoDelete() {
    guard let offer = session?.undoOffer else { return }
    land(routeGeneration) { session in
      session.undoOffer = nil
      session.endWhatThePressesBeforeLeftSaid()
    }
    act { await self.undo(offer) }
  }

  private func undo(_ offer: UndoOffer) async {
    let generation = routeGeneration
    let answer: UndoAnswer
    do {
      answer = try await store.restore(offer.note, timeZone: calendar.timeZone)
    } catch {
      // An offer of its own, as the timer of the one pressed runs still, and none ends it: until it is taken, or a delete
      // makes another, the sentence beside it says to try again. An offer that stands by now is of a delete whose turn
      // came before the Undo's, which the person pressed last
      let refused = UndoOffer(
        note: offer.note, isOfALockedNote: offer.isOfALockedNote,
        clearedSelection: offer.clearedSelection, isRefused: true)
      land(generation) { $0.undoOffer = refused }
      storeLog.error("the store refused an undo: \(error)")
      return
    }
    let id = if case .keptInCopy(let copy) = answer { copy } else { offer.note.id }
    if offer.isOfALockedNote { lookAtTheLockedNoteThatIsBack(id) }
    await readList(generation)
    await setUpDetail(generation)
    guard generation == routeGeneration else { return }
    // The copy, where another text stands in the note by now: it holds what was brought back
    if selectedNoteID == nil, offer.clearedSelection {
      select(id)
    }
    scheduleSync(generation)
  }

  // MARK: Becoming active, sync, the session's end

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
    let generation = routeGeneration
    guard Decisions.unlockPrompt(after: await keychain.read()) == nil,
      generation == routeGeneration
    else { return }
    await enterNotes(password: nil)
    trigger(.atOnce, routeGeneration)
  }

  /// Only a session syncs: on the unlock and setup screens the device has no key, and a sync's answer that it has none
  /// would begin those screens anew.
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
    land(generation) { session in
      session.status = answer
      if case .serverWithoutTheNotes = answer { return }
      session.endTheSentenceOfAServerWithoutTheNotes()
    }
    await readList(generation)
    await setUpDetail(generation)
    // Behind the edits typed so far, which are written over what the sync brought: a close before them would show the
    // person another text than the one typed
    act {
      await self.closeCopiesWhoseRowMoved(generation)
      await self.setUpDetail(generation)
    }
  }

  /// Closes each copy whose row holds another blob than the copy is of (the server sent another), none, or cannot be read.
  /// An act: no write of this device's stands between the read of a row and the look at the copy.
  private func closeCopiesWhoseRowMoved(_ generation: UInt) async {
    for id in (session?.openCopies ?? [:]).keys {
      var held: LockedNote?
      do {
        held = try await lockedBlob(of: id)
      } catch {
        logFailure(error)
      }
      land(generation) { session in
        guard session.openCopies[id]?.lock.blob != held else { return }
        session.closeCopy(id)
        // The prompt takes the text's place
        if session.password == nil { session.showAnotherDevicesLock(of: id) }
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
      beside { await self.syncNow() }
    }
  }

  private func scheduleSync(_ generation: UInt) {
    let token = UUID()
    guard land(generation, { $0.syncWait = token }) else { return }
    runAfter(waits.syncDelay) { [weak self] in await self?.syncWaitEnded(token) }
  }

  /// Syncs where `token` is the wait of the last edit still: a session that began since holds none of an earlier one's.
  func syncWaitEnded(_ token: UUID) async {
    guard session?.syncWait == token else { return }
    await syncNow()
  }

  /// The device's key is gone from the Keychain. The acts asked for until now end first, in the session they were asked
  /// for in: no other place leaves its screen.
  private func loseSession(_ generation: UInt) async {
    sessionLog.log("the session ends once its acts did: the Keychain holds no key any more")
    editor?.finishComposing()
    while hasActsLeft || isMovingNotes || !looksAtLockedNotes.isEmpty {
      await waitForTheChange()
      await settled()
      await looksAtLockedNotes.values.first?.value
      // Words begun while this waited
      editor?.finishComposing()
    }
    // The session stood meanwhile, and another sync may have ended it
    guard generation == routeGeneration else { return }
    enter(.ending)
    let generation = routeGeneration
    let answer = await readRecord()
    guard generation == routeGeneration else { return }
    await go(Decisions.route(after: answer, prompt: .firstDevice))
  }

  // MARK: A server that does not have this device's notes

  func askToUseThisServer() {
    guard case .serverWithoutTheNotes(let server) = session?.status else { return }
    land(routeGeneration) { $0.serverSwitch = .asking(server) }
  }

  /// `server` is what the window that was continued said the server has.
  func continueToUseThisServer(_ server: OtherServer) {
    land(routeGeneration) {
      switch server {
      case .noKeyring: $0.serverSwitch = .newPassword(FormState())
      case .anotherKeyring: $0.serverSwitch = .serversPassword(FormState())
      }
    }
  }

  /// Back to the notes, with nothing changed. A form that works stays: the server may have taken the password by then.
  func cancelServerSwitch() {
    land(routeGeneration) { session in
      if session.serverSwitch?.form?.isWorking != true { session.serverSwitch = nil }
    }
  }

  /// The form's submit. What the server has is read again here, as it may have got its database back, or a password made
  /// on another device, since the window was opened.
  func useThisServer(password: Password) async {
    guard let form = session?.serverSwitch, form.form?.isWorking == false else { return }
    let generation = routeGeneration
    land(generation) { $0.serverSwitch = form.with(FormState(isWorking: true)) }
    guard case .newPassword = form else {
      return await takeTheServersKey(password: password, generation)
    }
    do {
      if let key = try await makeKey(under: password) {
        await replaceKey(with: key, password: password, generation)
      } else {
        await takeTheServersKey(password: password, generation)
      }
    } catch {
      logFailure(error)
      let failure = Decisions.requestFailure(error, failed: .couldNotSetUp)
      land(generation) { $0.serverSwitch = .newPassword(FormState(failure: failure)) }
    }
  }

  private func takeTheServersKey(password: Password, _ generation: UInt) async {
    let keyring: KeyringResponse
    switch await readRecord() {
    case .present(let fetched, _):
      keyring = fetched
    case .absent:
      sessionLog.log("the server has no password any more: the form is the one that makes it")
      land(generation) { $0.serverSwitch = .newPassword(FormState()) }
      return
    case .missing(let missing):
      let failure = Decisions.requestFailure(missing, failed: .couldNotUseThisServer)
      land(generation) { $0.serverSwitch = .serversPassword(FormState(failure: failure)) }
      return
    }
    if case .key(let held) = await keychain.read(), Decisions.isRecord(keyring, of: held) == true {
      sessionLog.log("the server has this device's notes again: its key stays")
      land(generation) { $0.serverSwitch = nil }
      return await syncNow()
    }
    do {
      let key = try await runCrypto {
        try NotesCrypto.unwrapKeyring(keyring.blob, password: password)
      }
      await replaceKey(with: key, password: password, generation)
    } catch {
      logFailure(error)
      let failure = Decisions.keyringFailure(error, failed: .couldNotUseThisServer)
      land(generation) { $0.serverSwitch = .serversPassword(FormState(failure: failure)) }
    }
  }

  /// From here on the notes are this server's: each is sent to it, sealed under its key, by the sync's own rules, a locked
  /// one with the password it was locked with. The session goes on, with its open notes and what is typed.
  private func replaceKey(with key: SymmetricKey, password: Password, _ generation: UInt) async {
    // Its end sets the session's password, to the one that the other server took. Another can be pressed meanwhile, in the
    // Mac's window
    while changeAttempt != nil || isMovingNotes {
      sessionLog.log(
        "the server's key \(idOf: key) waits for the end of a password change"
      )
      await changeAttempt?.task.value
      await waitForTheChange()
    }
    guard generation == routeGeneration else { return }
    await keychain.save(key)
    sessionLog.log("the key of this device is the server's now: every note goes up to it")
    // Every locked note keeps the password it was locked with from here on, and none is one that a change left
    (haveNotesMoved, leftWraps) = (false, [])
    land(generation, password: .set(password)) { session in
      session.serverSwitch = nil
      session.status = .idle
      session.endTheSentenceOfAServerWithoutTheNotes()
      // Of the other server's password, which is no longer this device's
      session.change.unseenEnd = nil
      session.keptCommit?.movesItsOwnNotesAlone = true
      session.changeInDoubt = nil
    }
    await syncNow()
  }

  // MARK: Reads

  private func readList(_ generation: UInt) async {
    guard generation == routeGeneration else { return }
    lastListRead &+= 1
    let read = lastListRead
    await beforeListRead()
    do {
      let rows = try await store.notes()
      // Superseded by a read issued after it in the same session, which lands a list at least as new.
      guard read == lastListRead else { return }
      land(generation) { session in
        session.takeList(rows)
      }
    } catch {
      guard read == lastListRead else {
        // The later read says how the list stands
        logRefusal(.read, error)
        return
      }
      recordRefusal(.read, error, generation)
      return
    }
    endRefusal(of: .read, generation)
  }

  /// A derivation is slow enough to be felt on the main actor, so it runs off it.
  private nonisolated func runCrypto<T: Sendable>(
    _ work: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await Task.detached(priority: .userInitiated) { [beforeDerivation] in
      await beforeDerivation()
      return try work()
    }.value
  }
}
