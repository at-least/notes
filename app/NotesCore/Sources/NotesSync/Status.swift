import Foundation
import NotesAPI

public enum SyncStatus: Equatable, Sendable {
  case idle
  /// The device holds no key.
  case needsUnlock
  /// The server is not the one this device's notes were synced with: the run ended before it wrote or sent anything.
  case serverWithoutTheNotes(OtherServer)
  case failed(String)
  case retrying(String)
}

/// What a server that does not have this device's notes has in the place of their keyring.
public enum OtherServer: Equatable, Sendable {
  case noKeyring
  /// One of another key: another account's, or one made anew on a database that was emptied.
  case anotherKeyring
}

public enum KeychainReadFailure: Error {
  case unreadable
}

enum SyncEnd: Error, Equatable {
  case offline
  case serverProblem
  case cantSync
  case noKeyOnDevice
  case serverWithoutTheNotes(OtherServer)
  case keychainUnreadable
  /// `why` is for the log: what was found of the keyring, and what this build reads.
  case keyringUnusable(why: String)
  case undecryptable(id: String, versions: SavedVersions, editedAt: Int)
  case otherForm
  case untrustedServer
  /// The server was started since this run read its keyring, on another database it may be: what the run looked at says
  /// nothing of what the server has now.
  case serverStartedAgain

  init(_ error: NotesAPIError) {
    switch error {
    case .network:
      self = .offline
    case .serverError, .badResponse, .refusedAnswer:
      self = .serverProblem
    case .untrustedServer:
      self = .untrustedServer
    case .otherForm:
      self = .otherForm
    case .badRequest, .tooLarge, .cancelled:
      self = .cantSync
    }
  }
}

/// How a refusal's sentence names its note: a locked note's title is unreadable, so it is named by its edit time, the
/// time the list gives it. A deleted note has neither here, and nobody finds it in the list.
enum RefusedNote: Equatable {
  /// How much of a title's line is read, in Unicode scalars: far more than a sentence shows, as the markers in it are not
  /// shown, and far less than the line that a note too large to sync may be.
  static let mostReadOfALine = 10_000

  /// `lineGoesOn` where the title's line has more than was read of it.
  case titled(String, lineGoesOn: Bool = false)
  case locked(editedAt: Int)
  case deleted

  init(_ note: StoredNote) {
    switch note.body {
    case .living(.locked): self = .locked(editedAt: note.updatedAt)
    case .living(.text(let text)):
      let (title, lineGoesOn) = Note.beginningOfTitle(
        of: text, readingOfItsLine: Self.mostReadOfALine)
      self = .titled(title, lineGoesOn: lineGoesOn)
    case .deleted: self = .deleted
    }
  }
}

/// What one sync says of the notes that the server refused, over all its runs: the first of each kind.
struct Refusals: Equatable {
  struct Refused: Equatable {
    let id: String
    let name: RefusedNote
  }

  private(set) var tooLarge: Refused?
  private(set) var rejected: Refused?

  init(tooLarge: Refused? = nil, rejected: Refused? = nil) {
    (self.tooLarge, self.rejected) = (tooLarge, rejected)
  }

  /// Nil for an error that is not of the note alone.
  func refusing(_ error: NotesAPIError, _ note: Refused) -> Refusals? {
    // An earlier run may have been refused the same note, for the other cause it may be
    var refused = self
    refused.forget(note.id)
    switch error {
    case .tooLarge:
      refused.tooLarge = refused.tooLarge ?? note
    case .badRequest:
      refused.rejected = refused.rejected ?? note
    case .network, .serverError, .badResponse, .refusedAnswer, .untrustedServer, .otherForm,
      .cancelled:
      return nil
    }
    return refused
  }

  /// The server answered a put of the note `id` with something else than a refusal of it.
  mutating func forget(_ id: String) {
    if tooLarge?.id == id { tooLarge = nil }
    if rejected?.id == id { rejected = nil }
  }

  /// A note that waits no more has nothing that is refused.
  mutating func keep(only waiting: [String]) {
    for note in [tooLarge, rejected].compactMap({ $0 }) where !waiting.contains(note.id) {
      forget(note.id)
    }
  }
}

extension SyncStatus {
  init(end: SyncEnd?, refusals: Refusals, now: Int, locale: Locale, calendar: Calendar) {
    switch end {
    case .undecryptable(_, _, let editedAt):
      self = .failed(
        SyncMessages.undecryptable(editedAt: editedAt, now: now, locale: locale, calendar: calendar)
      )
    case .noKeyOnDevice:
      self = .needsUnlock
    case .serverWithoutTheNotes(let server):
      self = .serverWithoutTheNotes(server)
    case .keychainUnreadable:
      self = .failed(SyncMessages.keychainUnreadable)
    case .keyringUnusable:
      self = .failed(SyncMessages.keyringUnusable)
    case .otherForm:
      self = .failed(SyncMessages.otherForm)
    case .untrustedServer:
      self = .failed(SyncMessages.untrustedServer)
    case .serverProblem, .serverStartedAgain:
      self = .retrying(SyncMessages.serverProblem)
    case .cantSync:
      self = .retrying(SyncMessages.couldNotSync)
    case .offline, nil:
      // Too large wins over rejected: its message tells the user a way out.
      if let note = refusals.tooLarge?.name {
        self = .failed(SyncMessages.tooLarge(note, now: now, locale: locale, calendar: calendar))
      } else if let note = refusals.rejected?.name {
        self = .failed(SyncMessages.rejected(note, now: now, locale: locale, calendar: calendar))
      } else {
        self = .idle
      }
    }
  }
}

enum SyncMessages {
  static let keychainUnreadable =
    "Notes can't read its key in the Keychain. Unlock the device. Notes will try again."
  static let keyringUnusable =
    "The server's password record is damaged. Notes can't sync, lock, unlock or change a password until it is repaired."
  static let otherForm =
    "Notes couldn't sync. The server and this app are of different versions. Update the older one."

  static let untrustedServer =
    "Notes couldn't sync. The server's identity couldn't be verified. Notes will try again."

  static let couldNotSync = "Notes couldn't sync. Notes will try again."
  static let serverProblem = "Notes couldn't sync. The server had a problem. Notes will try again."
  static func undecryptable(editedAt: Int, now: Int, locale: Locale, calendar: Calendar) -> String {
    "A note last edited "
      + Note.relativeDate(of: editedAt, now: now, locale: locale, calendar: calendar)
      + " couldn't be decrypted. Notes can't sync until it is repaired. What you write stays on this device."
  }

  /// Of a delete that the server refused, whatever for: there is no text to shorten or to copy.
  static let deleted = "A deleted note couldn't sync."

  static func tooLarge(_ note: RefusedNote, now: Int, locale: Locale, calendar: Calendar) -> String
  {
    guard let name = name(note, now: now, locale: locale, calendar: calendar) else {
      return deleted
    }
    return name + " is too large to sync. Shorten it or split it."
  }

  static func rejected(_ note: RefusedNote, now: Int, locale: Locale, calendar: Calendar) -> String
  {
    guard let name = name(note, now: now, locale: locale, calendar: calendar) else {
      return deleted
    }
    return name + " couldn't sync. Copy its text into a new note."
  }

  /// The most characters of a title that a sentence shows: past them, what the person is to do would be out of sight.
  static let mostShownOfATitle = 60
  /// The most Unicode scalars of it, as a single character has no greatest length: ten for each, about what the
  /// longest emoji takes.
  static let mostScalarsShownOfATitle = 600

  private static func name(_ note: RefusedNote, now: Int, locale: Locale, calendar: Calendar)
    -> String?
  {
    switch note {
    case .deleted:
      return nil
    case .titled(let title, let lineGoesOn):
      let shown = title.prefix(mostShownOfATitle).unicodeScalars.prefix(mostScalarsShownOfATitle)
      let isCut = shown.endIndex < title.endIndex || lineGoesOn
      return "“\(String(shown))\(isCut ? "…" : "")”"
    case .locked(let editedAt):
      return "A locked note last edited "
        + Note.relativeDate(of: editedAt, now: now, locale: locale, calendar: calendar)
    }
  }
}
