import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesLog
import NotesSync

/// What the app decides from values alone: nothing is read, nothing is written.
enum Decisions {
  enum LockRoute: Equatable {
    case relock
    case sheet
    /// The password as the press read it: the session can drop it before the seal's turn (`sealsUnder`).
    case sealWithVerified(Password)
  }

  static func takesLockPress(canLock: Bool, seal: Seal?) -> Bool {
    switch seal {
    case .pressing, .sheet:
      return false
    case .refused, nil:
      return canLock
    }
  }

  static func lockRoute(noteIsOpen: Bool, verifiedPassword: Password?) -> LockRoute {
    if noteIsOpen {
      return .relock
    }
    if let verifiedPassword {
      return .sealWithVerified(verifiedPassword)
    }
    return .sheet
  }

  /// What the detail shows of a locked note that is not open.
  static func lockedDetail(
    _ state: LockedState, isSealedHere: Bool, hasPassword: Bool, isOpening: Bool
  ) -> Detail {
    let line = LockedLine(failure: state.failure, isWorking: isOpening)
    guard hasPassword, !state.asksForPassword else { return .prompt(line) }
    return state.isRelocked || isSealedHere ? .lockedLook(line) : .opening(line)
  }

  struct DetailSetup: Equatable {
    var state: LockedState?
    var startsOpen: Bool
  }

  /// The selected note's locked state after a read: kept while the row stays locked and not open, nil otherwise, so
  /// each time the note becomes locked while selected its state starts fresh.
  static func detailSetup(
    isLocked: Bool, hasCopy: Bool, standing: LockedState?, isSealedHere: Bool, hasPassword: Bool,
    isOpening: Bool
  ) -> DetailSetup {
    guard isLocked, !hasCopy else { return DetailSetup(state: nil, startsOpen: false) }
    let state = standing ?? LockedState()
    let startsOpen =
      state.failure == nil && !state.asksForPassword && !state.isRelocked && hasPassword
      && !isSealedHere && !isOpening
    return DetailSetup(state: state, startsOpen: startsOpen)
  }

  enum LaunchRoute: Equatable {
    case notes
    case unlock(UnlockPrompt, KeyringResponse)
    case setup
    /// `says` is the sentence on its screen.
    case noConnection(UnlockPrompt, says: Message)
  }

  /// The prompt a device asks under when the Keychain gave no key, or nil when it gave one.
  static func unlockPrompt(after read: KeychainRead) -> UnlockPrompt? {
    switch read {
    case .key:
      return nil
    case .notFound:
      return .firstDevice
    case .failed:
      return .keychainUnreadable
    }
  }

  /// The no-connection screen carries the prompt, so a recheck that reaches the record asks under it.
  static func route(after answer: RecordAnswer, prompt: UnlockPrompt) -> LaunchRoute {
    switch answer {
    case .present(let keyring, _):
      return .unlock(prompt, keyring)
    case .absent:
      return .setup
    case .missing(.otherForm):
      return .noConnection(prompt, says: .otherForm)
    case .missing(.unreachable), .missing(.sayingNothing):
      return .noConnection(prompt, says: .noConnectionScreen)
    }
  }

  static func noConnectionTitle(over sentence: Message) -> Message {
    sentence == .otherForm ? .cantUseServer : .cantReachServer
  }

  enum KeyringCheck: Equatable {
    case opens
    case refuses
    case unusable
    case unreachable
    case otherForm
    case unknown
  }

  /// What a record check means for the session's password: a typed one the record opens under is the account's, and
  /// is adopted into a session that holds none; the session's own that the record refuses is stale; any other answer
  /// says nothing about it.
  static func passwordAfterCheck(_ check: KeyringCheck, of password: KeyPassword) -> PasswordEdit {
    switch (password, check) {
    case (.typed(let typed), .opens):
      return .adopt(typed)
    case (.session(let held), .refuses):
      return .stale(held)
    case (.typed, _), (.session, _):
      return .keep
    }
  }

  static func keyringFailure(_ error: any Error, failed: Message) -> Message {
    switch keyringCheck(unwrapFailed: error) {
    case .refuses:
      return .wrongPassword
    case .unusable:
      return .keyringUnusable
    case .opens, .unreachable, .otherForm, .unknown:
      return failed
    }
  }

  /// Only a keyring that refuses the typed password too calls it incorrect: one it could not check may be the
  /// account's, and its field keeps the typing.
  static func typedOpenRefusal(keyring: KeyringCheck, typed: Password) -> OpenEnd {
    switch keyring {
    case .opens:
      return .refused(adopting: typed)
    case .refuses:
      return .wrongPassword
    case .unreachable:
      return .unconfirmed(.noConnection)
    case .otherForm:
      return .unconfirmed(.otherForm)
    case .unusable:
      return .unconfirmed(.keyringUnusable)
    case .unknown:
      return .unconfirmed(.couldNotUnlock)
    }
  }

  static func keyringCheck(unwrapFailed error: any Error) -> KeyringCheck {
    switch error {
    case NotesCrypto.Error.authenticationFailed:
      return .refuses
    case NotesCrypto.Error.unsupportedBlobFormat:
      return .unusable
    default:
      return .unknown
    }
  }

  /// A request that failed for transport alone leaves the server out of reach, and a path the server does not have is
  /// one of another form; any other failure says nothing about the record. Behind a certificate not to trust
  /// the server was not asked, so it is out of reach too.
  static func missingRecord(readFailed error: any Error) -> MissingRecord {
    switch error as? NotesAPIError {
    case .network, .untrustedServer:
      return .unreachable
    case .otherForm:
      return .otherForm
    default:
      return .sayingNothing
    }
  }

  static func requestFailure(_ error: any Error, failed: Message) -> Message {
    requestFailure(missingRecord(readFailed: error), failed: failed)
  }

  static func requestFailure(_ missing: MissingRecord, failed: Message) -> Message {
    switch missing {
    case .unreachable:
      return .noConnection
    case .otherForm:
      return .otherForm
    case .sayingNothing:
      return failed
    }
  }

  /// Whether the record is of `key`; nil where it does not parse, which each use of it says in its own words.
  static func isRecord(_ keyring: KeyringResponse, of key: SymmetricKey) -> Bool? {
    guard let keyID = try? NotesCrypto.keyringKeyID(keyring.blob) else { return nil }
    return keyID == NotesCrypto.keyID(for: key)
  }

  /// A record made for another key is of a server that does not have this device's notes. Any password is tried only
  /// after this look: one that another account's record refuses may be this account's still, and one that opens it is not
  /// this account's all the same. A key that cannot be read leaves it unsaid whose record it is, and no password is
  /// tried.
  static func sessionRecord(_ answer: RecordAnswer, heldKey: KeychainRead) -> SessionRecord {
    switch answer {
    case .absent:
      return .serverWithoutTheNotes
    case .missing(let missing):
      return .missing(missing)
    case .present(let keyring, let epoch):
      guard case .key(let key) = heldKey else { return .missing(.sayingNothing) }
      return isRecord(keyring, of: key) == false
        ? .serverWithoutTheNotes : .present(keyring, epoch: epoch)
    }
  }

  /// A read of the record that gave none, for a password that was to be checked against it.
  static func keyringCheck(_ answer: MissingRecord) -> KeyringCheck {
    switch answer {
    case .unreachable:
      return .unreachable
    case .otherForm:
      return .otherForm
    case .sayingNothing:
      return .unknown
    }
  }

  static func lostPutFailure(putError error: any Error, keyring: KeyringCheck) -> Message? {
    if keyring == .opens {
      return nil
    }
    return requestFailure(error, failed: .couldNotChangePassword)
  }

  static func sealEnd(_ answer: MissingRecord) -> SealEnd {
    switch answer {
    case .unreachable:
      return .unreachable
    case .otherForm:
      return .otherForm
    case .sayingNothing:
      return .failed
    }
  }

  static func sealEnd(verificationFailed error: any Error) -> SealEnd {
    switch keyringCheck(unwrapFailed: error) {
    case .refuses:
      return .refused
    case .unusable:
      return .damaged
    case .opens, .unreachable, .otherForm, .unknown:
      return .failed
    }
  }

  /// A note is locked under the session's password alone. Since the press, a password change can have given the session
  /// another one, and a check of the record or a change another device beat can have dropped the one the press began
  /// with. A typed one becomes the session's where it holds none.
  static func sealsUnder(_ password: KeyPassword, held: Password?) -> Bool {
    switch password {
    case .session(let pressed): held == pressed
    case .typed(let typed): held == nil || held == typed
    }
  }

  /// Whether a seal that ended so left what it was to lock as it was, for a cause that says nothing of the note: another
  /// device's lock may be in it by then.
  static func canStandOverAnotherLock(_ end: SealEnd) -> Bool {
    switch end {
    case .unreachable, .otherForm, .damaged, .failed: true
    case .sealed, .gone, .serverWithoutTheNotes, .refused, .failedOverAnotherLock: false
    }
  }

  struct SealOutcome: Equatable {
    var password: PasswordEdit
    /// What stands after the seal: nothing, the sheet with its sentence, or the press's line under the note.
    var seal: Seal?
    var sync: SyncTrigger
  }

  static func sealOutcome(
    _ end: SealEnd, of noteID: String, password: KeyPassword, selectedID: String?
  ) -> SealOutcome {
    let failure: Message
    var sync = SyncTrigger.none
    switch end {
    case .sealed:
      let edit: PasswordEdit =
        switch password {
        case .session: .keep
        case .typed(let typed): .adopt(typed)
        }
      return SealOutcome(password: edit, seal: nil, sync: .soon)
    case .gone:
      return SealOutcome(password: .keep, seal: nil, sync: .none)
    case .serverWithoutTheNotes:
      // The attention line says so too from this sync on, with its button
      (failure, sync) = (.serverWithoutTheNotes, .atOnce)
    case .refused:
      guard case .session(let held) = password else {
        return SealOutcome(
          password: .keep, seal: .sheet(LockSheet(noteID: noteID, failure: .wrongPassword)),
          sync: .none)
      }
      let standing: Seal =
        selectedID == noteID
        ? .sheet(LockSheet(noteID: noteID, failure: .changedElsewhere))
        : .refused(noteID: noteID, failure: .changedElsewhere)
      return SealOutcome(password: .stale(held), seal: standing, sync: .none)
    case .unreachable:
      failure = .noConnectionToLock
    case .otherForm:
      failure = .otherForm
    case .damaged:
      failure = .keyringUnusable
    case .failed:
      failure = .couldNotLock
    case .failedOverAnotherLock:
      failure = .lockedElsewhereFirst
    }
    switch password {
    case .typed:
      return SealOutcome(
        password: .keep, seal: .sheet(LockSheet(noteID: noteID, failure: failure)), sync: sync)
    case .session:
      return SealOutcome(
        password: .keep, seal: .refused(noteID: noteID, failure: failure), sync: sync)
    }
  }

  static func openEnd(refusedBy error: any Error) -> OpenEnd {
    if case NotesCrypto.Error.unsupportedBlobFormat = error { .unreadable } else { .wrongPassword }
  }

  struct OpenOutcome: Equatable {
    var password: PasswordEdit
    /// The selected note's locked state after the open: nil once its copy opened.
    var locked: LockedState?
  }

  /// `standing` is the opened note's locked state, nil when the note is no longer the selection.
  static func openOutcome(_ end: OpenEnd, standing: LockedState?) -> OpenOutcome {
    var locked = standing
    let sentence: Message
    switch end {
    case .opened:
      return OpenOutcome(password: .keep, locked: nil)
    case .gone, .lockedHere:
      return OpenOutcome(password: .keep, locked: standing)
    case .refused(let adopting):
      locked?.failure = .lockedWithAnotherPassword
      locked?.asksForPassword = true
      return OpenOutcome(password: adopting.map(PasswordEdit.adopt) ?? .keep, locked: locked)
    case .moved, .rowUnreadable:
      sentence = .couldNotUnlock
    case .unreadable:
      sentence = .unlockNoteUnreadable
    case .wrongPassword:
      sentence = .wrongPassword
    case .unconfirmed(let message):
      sentence = message
    }
    locked?.failure = sentence
    return OpenOutcome(password: .keep, locked: locked)
  }

  static func changeEnd(_ answer: MissingRecord) -> ChangeEnd {
    switch answer {
    case .unreachable:
      return .failed(.noConnection)
    case .otherForm:
      return .failed(.otherForm)
    case .sayingNothing:
      return .failed(.couldNotChangePassword)
    }
  }

  struct ChangeOutcome: Equatable {
    var password: PasswordEdit
    /// True only while the commit and its settle still run after the record took the new password.
    var isWorking: Bool
    var closesForm: Bool
    var failure: Message?
    var sync: SyncTrigger
  }

  /// A finished change took the new password when the record did, before its write.
  static func changeOutcome(_ end: ChangeEnd) -> ChangeOutcome {
    switch end {
    case .recordTook(let new):
      return ChangeOutcome(
        password: .set(new), isWorking: true, closesForm: false, failure: nil, sync: .none)
    case .finished:
      return ChangeOutcome(
        password: .keep, isWorking: false, closesForm: true, failure: nil, sync: .soon)
    case .serverWithoutTheNotes:
      return ChangeOutcome(
        password: .keep, isWorking: false, closesForm: false, failure: .serverWithoutTheNotes,
        sync: .atOnce)
    case .failed(let message):
      return ChangeOutcome(
        password: .keep, isWorking: false, closesForm: false, failure: message, sync: .none)
    case .beaten:
      return ChangeOutcome(
        password: .drop, isWorking: false, closesForm: false, failure: .changedElsewhere,
        sync: .none)
    }
  }

  /// What the attention line says of a change whose form was gone as it ended.
  static func unseenChangeEnd(_ outcome: ChangeOutcome) -> UnseenChangeEnd? {
    outcome.closesForm ? .finished : outcome.failure.map(UnseenChangeEnd.failed)
  }

  enum ChangePasswordPane: Equatable {
    case form
    case unavailable(Message)
  }

  static func changePasswordPane(_ route: Route) -> ChangePasswordPane {
    switch route {
    case .notes:
      return .form
    case .setup:
      return .unavailable(.changePasswordNeedsSetup)
    case .noConnection(_, says: .otherForm):
      return .unavailable(.otherForm)
    case .noConnection:
      return .unavailable(.changePasswordNeedsConnection)
    case .launching, .unlock, .ending:
      return .unavailable(.changePasswordNeedsUnlock)
    }
  }

  /// The Mac's window closes as this turns false: the form went with the notes screen, or the model ended it with the change
  /// that finished.
  static func changePasswordWindowStands(_ pane: ChangePasswordPane, form: ChangeForm?) -> Bool {
    pane == .form && form?.isShown != false
  }

  /// Whether the File menu's Delete Note can be pressed. Nil is a window that is not the Notes one, and an app whose store
  /// is not open.
  static func offersDeleteNote(isNotesWindowTheKeyOne: Bool?, canDeleteANote: Bool?) -> Bool {
    isNotesWindowTheKeyOne == true && canDeleteANote == true
  }

  /// The button shows the note's state: an open locked note shows its lock open, and the press shuts it.
  static func lockToolbarGlyph(noteIsLocked: Bool) -> String {
    noteIsLocked ? "lock.open" : "lock"
  }

  struct RowLines: Equatable, NotShown {
    let title: String
    let isLocked: Bool
    let date: String
    let preview: String?
  }

  /// What stands for the title of a note whose text is not shown.
  static func name(of locked: LockedNote) -> Message {
    locked.isConflictCopy ? .lockedConflictedCopy : .lockedNote
  }

  static func rowLines(
    of content: Content, updatedAt: Int, now: Int, locale: Locale, calendar: Calendar
  ) -> RowLines {
    let date = Note.relativeDate(of: updatedAt, now: now, locale: locale, calendar: calendar)
    let text: String
    switch content {
    case .locked(let locked):
      return RowLines(title: name(of: locked).text, isLocked: true, date: date, preview: nil)
    case .text(let held):
      text = held
    }
    // The first is the title's (`Note.title`): blank is what that passes over, spaces alone included
    let lines = text.split(whereSeparator: \.isNewline).filter {
      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    let second =
      lines.count > 1
      ? InlineMarkdown.plain(line: lines[1].trimmingCharacters(in: .whitespaces)) : ""
    return RowLines(
      title: Note.title(of: text), isLocked: false, date: date,
      preview: second.isEmpty ? nil : second)
  }

  /// The refusal of the store that the attention line says. An Undo's comes first, as the button beside the line is its own;
  /// then the newest one of a press; and a read's, which nobody pressed for, last. That stands under an open note, where
  /// one is.
  static func refusalSaidFirst(
    _ refusals: [StoreRefusal], isUndoRefused: Bool, isNoteOpen: Bool
  ) -> Message? {
    if isUndoRefused { return .couldNotUndo }
    if let pressed = refusals.last(where: { $0 != .read }) { return pressed.message }
    return !isNoteOpen && refusals.contains(.read) ? .couldNotRead : nil
  }

  static func selectionAfterDelete(deletedID: String, in visible: [String], selectedID: String?)
    -> String?
  {
    guard selectedID == deletedID else { return nil }
    let remaining = visible.filter { $0 != deletedID }
    guard !remaining.isEmpty else { return nil }
    // A search hides it: no row stood at its place
    guard let index = visible.firstIndex(of: deletedID) else { return nil }
    return remaining[min(index, remaining.count - 1)]
  }
}

enum KeyPassword: Equatable {
  case typed(Password)
  case session(Password)

  var value: Password {
    switch self {
    case .typed(let password), .session(let password):
      return password
    }
  }
}

/// What a read of the record gave. `epoch` is that of the server's start that answered: a change of the password puts on
/// it.
enum RecordAnswer: Equatable {
  case present(KeyringResponse, epoch: String)
  /// The server has none: no password was made on it yet.
  case absent
  case missing(MissingRecord)
}

/// The record as a session asks for it, whose key it is to be of.
enum SessionRecord: Equatable {
  case present(KeyringResponse, epoch: String)
  case serverWithoutTheNotes
  case missing(MissingRecord)
}

enum MissingRecord: Equatable {
  case unreachable
  /// The server has no such path: it and this app are of different versions.
  case otherForm
  case sayingNothing
}
