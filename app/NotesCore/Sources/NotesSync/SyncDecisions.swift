import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

/// One sync write to one note.
enum NoteWrite: Equatable, Sendable {
  /// The page brought a note the store held none of.
  case insert(id: String, Content, base: Int, editedAt: Int)
  /// `read` is the note as read before deciding: the write lands only where the note still holds that revision, so a
  /// write the app made meanwhile stands, and the next sync handles the note. The copy, a new note, is inserted only if
  /// the edit lands.
  case change(read: StoredNote, Edit, copy: ConflictCopy?)

  /// The note stands on the server's version and waits again, or a copy waits: the same sync pushes once more.
  var leavesSomethingWaiting: Bool {
    switch self {
    case .insert: false
    case .change(_, .rebase, _): true
    case .change(_, _, let copy): copy != nil
    }
  }
}

enum Edit: Equatable, Sendable {
  /// The server holds what the note holds: it stands on that version and stops waiting.
  case stand(base: Int)
  /// The note keeps its content, moves onto the server's version and waits to go up again.
  case rebase(base: Int)
  /// The note takes the server's content, version and edit time, and does not wait.
  case take(Content, base: Int, editedAt: Int)
  case remove
}

struct ConflictCopy: Equatable, Sendable {
  let id: String
  let text: String
  let editedAt: Int
}

/// What an accepted upload leaves of a note the app wrote meanwhile, which keeps waiting.
enum AcceptedOverAppWrite: Equatable, Sendable {
  /// The note stands on the version its own upload made, so its next push does not meet that upload.
  case moveOnto(base: Int)
  /// A never-accepted note deleted meanwhile left no row: a delete waiting on the new version keeps the same sync's
  /// pull from bringing it back.
  case deleteWaiting(base: Int, editedAt: Int)
}

/// A page of the walk from 0 that a new epoch begins: what the store remembers of it.
struct WalkPage: Equatable, Sendable {
  let ids: [String]
  let isFirst: Bool
  let isLast: Bool
}

enum PagePlan: Equatable {
  case refetchFromZero
  /// The page says that more follow and does not move on.
  case stalled
  case apply(WalkPage?)
}

/// Where the pull stands, once a page landed.
struct PullPoint: Equatable, Sendable {
  let resume: Int
  let epoch: String
  let isWalking: Bool
}

enum SyncDecisions {
  static func keyringCheck(blob: Data, key: SymmetricKey) -> SyncEnd? {
    do {
      let matches = try NotesCrypto.keyringKeyID(blob) == NotesCrypto.keyID(for: key)
      return matches ? nil : .needsUnlock(.keyringOfAnotherKey)
    } catch {
      return .keyringUnusable
    }
  }

  static func wireContent(of note: StoredNote, key: SymmetricKey) throws -> NoteContent {
    switch note.body {
    case .deleted: return .deleted
    case .living(.locked(let blob)): return .live(blob)
    case .living(.text(let text)):
      return .live(try NotesCrypto.encryptNote(text, id: note.id, key: key))
    }
  }

  /// `newID` is drawn only for a conflict copy.
  static func pushWrite(
    local: StoredNote, outcome: PutNoteOutcome, key: SymmetricKey, timeZone: TimeZone,
    newID: () -> String
  ) throws(SyncEnd) -> NoteWrite {
    func write(_ edit: Edit, copy: ConflictCopy? = nil) -> NoteWrite {
      .change(read: local, edit, copy: copy)
    }
    func copy(_ text: String, of title: String, datedBy row: NoteRow) -> ConflictCopy {
      ConflictCopy(
        id: newID(),
        text: conflictCopyText(
          localTitle: title, editedAt: row.updatedAt, copied: text,
          timeZone: timeZone),
        editedAt: row.updatedAt)
    }
    switch outcome {
    case .applied(let version):
      return write(local.body == .deleted ? .remove : .stand(base: version))
    case .conflict(nil):
      return write(.rebase(base: 0))
    case .conflict(let current?):
      let version = current.version
      if version < local.base { return write(.rebase(base: version)) }
      switch (local.body, current.content) {
      case (.deleted, .deleted):
        return write(.remove)
      case (_, .deleted):
        return write(.rebase(base: version))
      case (.deleted, .live(let blob)):
        return write(
          .take(
            try content(of: blob, row: current, key: key), base: version,
            editedAt: current.updatedAt))
      case (.living(.locked(let held)), .live(let blob)):
        return write(held == blob ? .stand(base: version) : .rebase(base: version))
      case (.living(.text(let text)), .live(let blob)) where NotesCrypto.isLockedNote(blob):
        return write(
          .take(.locked(blob), base: version, editedAt: current.updatedAt),
          copy: copy(text, of: Note.title(of: text), datedBy: current))
      case (.living(.text(let text)), .live(let blob)):
        let serverText = try open(blob, row: current, key: key)
        if serverText == text { return write(.stand(base: version)) }
        return write(
          .rebase(base: version), copy: copy(serverText, of: Note.title(of: text), datedBy: current)
        )
      }
    }
  }

  /// `current` is the note as the store holds it now; a note no longer on the version sent is left as it is.
  static func acceptedOverAppWrite(sent: StoredNote, current: StoredNote?, version: Int)
    -> AcceptedOverAppWrite?
  {
    guard let current else {
      return sent.base == 0 ? .deleteWaiting(base: version, editedAt: sent.updatedAt) : nil
    }
    return current.base == sent.base ? .moveOnto(base: version) : nil
  }

  static func conflictCopyText(
    localTitle: String, editedAt: Int, copied: String, timeZone: TimeZone
  ) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    let date = Date(timeIntervalSince1970: Double(editedAt) / 1000)
    return "Conflicted copy of “\(localTitle)”, \(formatter.string(from: date))\n\n\(copied)"
  }

  /// A row is opened only when its content is taken: a row the page leaves alone cannot end the run.
  static func pullWrites(local: [String: StoredNote], rows: [NoteRow], key: SymmetricKey)
    throws(SyncEnd) -> [NoteWrite]
  {
    // Each row is decided against the note as it was read, which a second row of it would not find
    guard Set(rows.map(\.id)).count == rows.count else { throw .serverProblem }
    var writes: [NoteWrite] = []
    for row in rows {
      guard let read = local[row.id] else {
        guard case .live(let blob) = row.content else { continue }
        writes.append(
          .insert(
            id: row.id, try content(of: blob, row: row, key: key), base: row.version,
            editedAt: row.updatedAt))
        continue
      }
      if read.isWaiting { continue }
      let edit: Edit
      if row.version < read.base {
        edit = .rebase(base: row.version)
      } else {
        switch row.content {
        case .deleted:
          edit = .remove
        case .live where row.version == read.base:
          continue
        case .live(let blob):
          edit = .take(
            try content(of: blob, row: row, key: key), base: row.version, editedAt: row.updatedAt)
        }
      }
      writes.append(.change(read: read, edit, copy: nil))
    }
    return writes
  }

  private static func content(of blob: Data, row: NoteRow, key: SymmetricKey) throws(SyncEnd)
    -> Content
  {
    NotesCrypto.isLockedNote(blob) ? .locked(blob) : .text(try open(blob, row: row, key: key))
  }

  private static func open(_ blob: Data, row: NoteRow, key: SymmetricKey) throws(SyncEnd) -> String
  {
    do {
      return try NotesCrypto.decryptNote(blob, id: row.id, key: key)
    } catch {
      throw .undecryptable(id: row.id, version: row.version, editedAt: row.updatedAt)
    }
  }

  static func plan(for page: ChangesResponse, since: Int, point: PullPoint?) -> PagePlan {
    let beginsWalk = page.epoch != point?.epoch
    if beginsWalk && since != 0 { return .refetchFromZero }
    if page.hasMore && page.next == since { return .stalled }
    guard beginsWalk || point?.isWalking == true else { return .apply(nil) }
    return .apply(
      WalkPage(ids: page.notes.map(\.id), isFirst: beginsWalk, isLast: !page.hasMore))
  }
}
