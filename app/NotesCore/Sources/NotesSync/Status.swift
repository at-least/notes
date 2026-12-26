import Foundation
import NotesAPI
public import NotesLog

/// Not shown, as the sentence of a refused note quotes its title.
public enum SyncStatus: Equatable, Sendable, NotShown {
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

public enum KeychainReadFailure: ErrorForTheLog {
  case unreadable

  public var lineInTheLog: LogLine {
    switch self {
    case .unreadable: "the Keychain was not read"
    }
  }
}

enum SyncEnd: ErrorForTheLog, Equatable {
  case offline
  case serverProblem
  case cantSync
  case noKeyOnDevice
  case serverWithoutTheNotes(OtherServer)
  case keychainUnreadable
  /// `why` is for the log: what was found of the keyring, and what this build reads.
  case keyringUnusable(why: LogLine)
  case undecryptable(id: String, versions: SavedVersions, editedAt: Int)
  case otherForm
  case untrustedServer
  /// The server was started since this run read its keyring, on another database it may be: what the run looked at says
  /// nothing of what the server has now.
  case serverStartedAgain

  var lineInTheLog: LogLine {
    switch self {
    case .offline: "offline"
    case .serverProblem: "serverProblem"
    case .cantSync: "cantSync"
    case .noKeyOnDevice: "noKeyOnDevice"
    case .serverWithoutTheNotes(.noKeyring): "serverWithoutTheNotes: it has no keyring"
    case .serverWithoutTheNotes(.anotherKeyring):
      "serverWithoutTheNotes: its keyring is of another key"
    case .keychainUnreadable: "keychainUnreadable"
    case .keyringUnusable(let why): "keyringUnusable: \(why)"
    case .undecryptable(let id, let versions, let editedAt):
      "undecryptable: note \(id: id) on versions \(versions), edited at \(editedAt)"
    case .otherForm: "otherForm"
    case .untrustedServer: "untrustedServer"
    case .serverStartedAgain: "serverStartedAgain"
    }
  }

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
/// time the list gives it.
enum RefusedNote: Equatable, NotShown {
  /// How much of a title's line is read, in Unicode scalars: far more than a sentence shows, as the markers in it are not
  /// shown, and far less than the line that a note too large to sync may be.
  static let mostReadOfALine = 10_000

  /// `lineGoesOn` where the title's line has more than was read of it.
  case titled(String, lineGoesOn: Bool = false)
  case locked(editedAt: Int)

  init(_ note: Note) {
    switch note.content {
    case .locked: self = .locked(editedAt: note.updatedAt)
    case .text(let text):
      let (title, lineGoesOn) = Note.beginningOfTitle(
        of: text, readingOfItsLine: Self.mostReadOfALine)
      self = .titled(title, lineGoesOn: lineGoesOn)
    }
  }
}

/// What one sync says of the notes that the server refused, over all its runs: for each cause the first note that has a
/// text, and the first deleted one. A deleted note is kept beside the others, whichever was refused first: it is said only
/// where no text was refused, as its sentence tells the person no way out, and it is still there to be said once the
/// server took the text.
struct Refusals: Equatable {
  /// A note that is there, with the name its sentence has for it.
  struct Living: Equatable {
    let id: String
    let name: RefusedNote
  }

  enum Refused: Equatable {
    case living(Living)
    /// It has no name: nobody finds it in the list.
    case deleted(id: String)

    init(_ stored: StoredNote) {
      self =
        if let note = stored.note {
          .living(Living(id: note.id, name: RefusedNote(note)))
        } else {
          .deleted(id: stored.id)
        }
    }

    var id: String {
      switch self {
      case .living(let note): note.id
      case .deleted(let id): id
      }
    }
  }

  private(set) var tooLarge: Living?
  private(set) var rejected: Living?
  /// The id of one refused for either cause, which its one sentence does not tell apart.
  private(set) var deletedID: String?

  init(tooLarge: Living? = nil, rejected: Living? = nil, deletedID: String? = nil) {
    (self.tooLarge, self.rejected, self.deletedID) = (tooLarge, rejected, deletedID)
  }

  /// Nil for an error that is not of the note alone.
  func refusing(_ error: NotesAPIError, _ note: Refused) -> Refusals? {
    // An earlier run may have been refused the same note, for the other cause it may be
    var refused = self
    refused.forget(note.id)
    switch (error, note) {
    case (.tooLarge, .living(let living)):
      refused.tooLarge = refused.tooLarge ?? living
    case (.badRequest, .living(let living)):
      refused.rejected = refused.rejected ?? living
    case (.tooLarge, .deleted(let id)), (.badRequest, .deleted(let id)):
      refused.deletedID = refused.deletedID ?? id
    case (.network, _), (.serverError, _), (.badResponse, _), (.refusedAnswer, _),
      (.untrustedServer, _), (.otherForm, _), (.cancelled, _):
      return nil
    }
    return refused
  }

  /// The server answered a put of the note `id` with something else than a refusal of it.
  mutating func forget(_ id: String) {
    if tooLarge?.id == id { tooLarge = nil }
    if rejected?.id == id { rejected = nil }
    if deletedID == id { deletedID = nil }
  }

  /// A note that waits no more has nothing that is refused.
  mutating func keep(only waiting: [String]) {
    for id in [tooLarge?.id, rejected?.id, deletedID].compactMap({ $0 }) where !waiting.contains(id)
    {
      forget(id)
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
      } else if refusals.deletedID != nil {
        self = .failed(SyncMessages.deleted)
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
    name(note, now: now, locale: locale, calendar: calendar)
      + " is too large to sync. Shorten it or split it."
  }

  static func rejected(_ note: RefusedNote, now: Int, locale: Locale, calendar: Calendar) -> String
  {
    name(note, now: now, locale: locale, calendar: calendar)
      + " couldn't sync. Copy its text into a new note."
  }

  /// The most characters of a title that a sentence shows: past them, what the person is to do would be out of sight.
  static let mostShownOfATitle = 60
  /// The most Unicode scalars of it, as a single character has no greatest length: ten for each, about what the
  /// longest emoji takes.
  static let mostScalarsShownOfATitle = 600

  private static func name(_ note: RefusedNote, now: Int, locale: Locale, calendar: Calendar)
    -> String
  {
    switch note {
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
