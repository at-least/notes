import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesLog

/// How a row of the server stands to the version a note was made from (PLAN.md, "Server contract", Versions). It is made
/// here alone, and nothing else compares versions.
enum RowStanding: Equatable {
  case same
  /// The server has a content made from the note's, or from what the note was made from.
  case newer
  /// The server lost the note's version: its database went back.
  case serverWentBack
  /// Two contents made apart, of which neither is the newer.
  case parted

  init(of row: SavedVersions, to base: SavedVersions) {
    self =
      switch (row.covers(base), base.covers(row)) {
      case (true, true): .same
      case (true, false): .newer
      case (false, true): .serverWentBack
      case (false, false): .parted
      }
  }
}

/// One sync write to one note.
enum NoteWrite: Equatable, Sendable {
  /// A page brought a note the store holds none of.
  case insert(id: String, Content, base: SavedVersions, editedAt: Int)
  /// `read` is the note as read before deciding: the write lands only where the note still holds that revision, so a
  /// write the app made during a put stands, and the next sync handles the note. The copy, a new note, is inserted only if
  /// the edit lands.
  case change(read: StoredNote, Edit, copy: ConflictCopy?)

  var noteID: String {
    switch self {
    case .insert(let id, _, _, _): id
    case .change(let read, _, _): read.id
    }
  }

  /// Whether the write, landed, leaves something that is to go up: the same sync pushes once more.
  var leavesSomethingWaiting: Bool {
    switch self {
    case .insert: false
    case .change(_, .keep, _), .change(_, .ownSave, _): true
    case .change(_, .accepted, let copy), .change(_, .stand, let copy), .change(_, .take, let copy),
      .change(_, .remove, let copy):
      copy != nil
    }
  }
}

enum Edit: Equatable, Sendable {
  /// The server took what was put, or a put before it that held the same and whose answer was lost: the note stands on the
  /// versions that made and stops waiting, and a delete that was waiting is gone. Where the app wrote meanwhile, the note
  /// stands on them all the same and waits, so its next push does not meet this one.
  case accepted(on: SavedVersions)
  /// The row holds a save of this device's whose answer was lost, and the note another content by now: it stands on the
  /// row's versions, wherever the app wrote meanwhile too, and waits as it did.
  case ownSave(on: SavedVersions)
  /// The server holds what the note holds: it stands on those versions and stops waiting.
  case stand(on: SavedVersions)
  /// The note keeps its content and goes up again.
  case keep(on: SavedVersions, as: Waiting)
  /// The note takes the server's content, versions and edit time, and does not wait.
  case take(Content, on: SavedVersions, editedAt: Int)
  case remove
}

struct ConflictCopy: Equatable, Sendable {
  let id: String
  let content: Content
  let editedAt: Int
  /// The versions of the row the note met, for the log.
  let met: SavedVersions
}

/// A page of the walk from 0 that a new epoch begins: what the store remembers of it.
struct WalkPage: Equatable, Sendable {
  let ids: [String]
  let isFirst: Bool
  let isLast: Bool
}

/// An answer of the server that the contract rules out, with what its line in the log shows of it.
enum RuledOutAnswer: Error, Equatable {
  case rowOfAnotherNote(asked: String, named: String)
  /// A refused put's row: the server takes a put whose base covers it. A page's row meets a waiting note on an empty base
  /// alone, which covers no saved row.
  case rowCoveredByTheBaseOfAWaitingNote(note: String, base: SavedVersions, row: SavedVersions)
  case pageNamingANoteTwice(note: String)
  /// The page ends behind the point it was asked from, or on it while it says that more follow, or it has no row and ends
  /// elsewhere than on it.
  case pageThatDoesNotGoOn(rows: Int, since: Int, next: Int, hasMore: Bool)
  case pullWithoutAnEnd(pages: Int, since: Int, next: Int)
}

extension RuledOutAnswer: CustomStringConvertible {
  var description: String {
    switch self {
    case .rowOfAnotherNote(let asked, let named):
      "a refused put of note \(asked) answered with the row of note \(named)"
    case .rowCoveredByTheBaseOfAWaitingNote(let note, let base, let row):
      "a row on versions \(row.json) that met note \(note), which waits on base \(base.json): that base covers the row, and a row that meets a waiting note is to be one its base does not cover, as the server takes a put on a base that does; look at the server's answer to the put of this note (409), or, where none was refused, at what decided a page's row for a waiting note (SyncDecisions.pullWrites)"
    case .pageNamingANoteTwice(let note):
      "a page that names note \(note) twice"
    case .pullWithoutAnEnd(let pages, let since, let next):
      "a pull of \(pages) pages from \(since) to \(next), with more to come: a run takes no more, and what it took is written, so the next goes on from \(next)"
    case .pageThatDoesNotGoOn(let rows, let since, let next, let hasMore):
      "a page of \(rows) rows asked from \(since) that ends at \(next), \(hasMore ? "with" : "without") more to come"
    }
  }
}

enum PagePlan: Equatable {
  case doesNotGoOn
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
      return matches ? nil : .serverWithoutTheNotes(.anotherKeyring)
    } catch {
      return .keyringUnusable(why: "\(error)")
    }
  }

  static func wireContent(of note: StoredNote, key: SymmetricKey) throws -> NoteContent {
    switch note.body {
    case .deleted: return .deleted
    case .living(.locked(let locked)):
      return .live(try NotesCrypto.encryptLockedNote(locked, id: note.id, key: key))
    case .living(.text(let text)):
      return .live(try NotesCrypto.encryptNote(text, id: note.id, key: key))
    }
  }

  /// What the server's answer to the put of `sent`, a note as read before it, makes of the note.
  static func answerWrite(
    sent: StoredNote, outcome: PutNoteOutcome, key: SymmetricKey, timeZone: TimeZone,
    newID: () -> String
  ) throws -> NoteWrite {
    switch outcome {
    case .applied(let versions):
      return .change(read: sent, .accepted(on: versions), copy: nil)
    case .conflict(let current):
      // The id is in the authenticated data of what the row holds, and is never the server's to say
      guard current.id == sent.id else {
        throw RuledOutAnswer.rowOfAnotherNote(asked: sent.id, named: current.id)
      }
      return try write(over: sent, row: current, key: key, timeZone: timeZone, newID: newID)
    case .otherEpoch:
      throw SyncEnd.serverStartedAgain
    }
  }

  /// What a row of the server makes of the note `read`: a refused put's, or a page's.
  ///
  /// The base of a note that waits does not cover the row: the server takes a put whose base does, and a page's row is
  /// decided for a waiting note on an empty base alone, which covers no saved row. One that came here all the same would
  /// stop waiting with its content never sent, so it is refused.
  ///
  /// `newID` is drawn only for a conflict copy, and a row is opened only when its content is taken or compared.
  static func write(
    over read: StoredNote, row: NoteRow, key: SymmetricKey, timeZone: TimeZone,
    newID: () -> String
  ) throws -> NoteWrite {
    func write(_ edit: Edit) -> NoteWrite { .change(read: read, edit, copy: nil) }
    if read.waiting != .no {
      guard !read.base.covers(row.versions) else {
        throw RuledOutAnswer.rowCoveredByTheBaseOfAWaitingNote(
          note: read.id, base: read.base, row: row.versions)
      }
      if case .live(let blob) = row.content, read.sent.contains(SentHash(of: blob)) {
        let isWhatItHolds = read.body == .living(try content(of: blob, row: row, key: key))
        return write(isWhatItHolds ? .accepted(on: row.versions) : .ownSave(on: row.versions))
      }
    }
    if read.waiting != .edited {
      switch RowStanding(of: row.versions, to: read.base) {
      case .same:
        return write(.stand(on: row.versions))
      case .serverWentBack:
        return write(.keep(on: read.base, as: .lost))
      case .newer:
        guard case .live(let blob) = row.content else { return write(.remove) }
        return write(
          .take(
            try content(of: blob, row: row, key: key), on: row.versions, editedAt: row.updatedAt))
      case .parted:
        break
      }
    }
    return try meeting(read, row, key: key, timeZone: timeZone, newID: newID)
  }

  /// Two contents made apart: the table of PLAN.md's "What a sync decides". What stands on both versions is no saved one,
  /// so it waits as an edit.
  private static func meeting(
    _ read: StoredNote, _ row: NoteRow, key: SymmetricKey, timeZone: TimeZone, newID: () -> String
  ) throws(SyncEnd) -> NoteWrite {
    let keep = Edit.keep(on: read.base.joined(with: row.versions), as: .edited)
    func write(_ edit: Edit) -> NoteWrite { .change(read: read, edit, copy: nil) }
    func write(_ edit: Edit, copying copied: Content, metIn note: Content) -> NoteWrite {
      let copy = conflictCopy(
        of: copied, metIn: note, editedAt: row.updatedAt, timeZone: timeZone)
      return .change(
        read: read, edit,
        copy: ConflictCopy(
          id: newID(), content: copy, editedAt: row.updatedAt, met: row.versions))
    }
    let here: Content
    let there: Content
    switch (read.body, row.content) {
    case (.deleted, .deleted):
      return write(.remove)
    case (.living, .deleted):
      return write(keep)
    case (.deleted, .live(let blob)):
      return write(
        .take(try content(of: blob, row: row, key: key), on: row.versions, editedAt: row.updatedAt))
    case (.living(let held), .live(let blob)):
      here = held
      there = try content(of: blob, row: row, key: key)
    }
    if here == there { return write(.stand(on: row.versions)) }
    // The lock wins over a text, and one of a form this build does not know over a lock too, which a device of that form
    // may have made of this one: nothing replaces it on the server, and nothing of it goes up from here
    if case .locked(let lock) = there, here.isText || !lock.isOfAKnownForm {
      return write(
        .take(there, on: row.versions, editedAt: row.updatedAt), copying: here, metIn: there)
    }
    return write(keep, copying: there, metIn: here)
  }

  /// What a new note holds of `copied`, which met another content in a note that goes on with `note`: a lock as it is, and
  /// a text under a line that names the note, by the text's own title where the note is locked.
  static func conflictCopy(
    of copied: Content, metIn note: Content, editedAt: Int, timeZone: TimeZone
  ) -> Content {
    let text: String
    switch copied {
    case .locked(let locked): return .locked(locked.asConflictCopy())
    case .text(let held): text = held
    }
    let title =
      if case .text(let named) = note { Note.title(of: named) } else { Note.title(of: text) }
    return .text(
      conflictCopyText(localTitle: title, editedAt: editedAt, copied: text, timeZone: timeZone))
  }

  static func conflictCopyText(
    localTitle: String, editedAt: Int, copied: String, timeZone: TimeZone
  ) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    let date = Date(timeIntervalSince1970: Double(editedAt) / 1000)
    // A title can hold line breaks, as `&#10;` is read as one, and the line ends at the first
    let title = localTitle.split(whereSeparator: \.isNewline).joined(separator: " ")
    return "Conflicted copy of “\(title)”, \(formatter.string(from: date))\(underTheLine)\(copied)"
  }

  private static let underTheLine = "\n\n"

  /// The conflict copy `copy` with `text` under its line, which stays as it is; nil where anything but `held` stands under
  /// it. Whether the line is the one that this device wrote is asked of the row that names the copy (`TypedCopy`).
  static func conflictCopyText(_ copy: String, holding held: String, takes text: String) -> String?
  {
    guard let gap = copy.utf8.firstRange(of: underTheLine.utf8),
      copy.utf8[gap.upperBound...].elementsEqual(held.utf8)
    else { return nil }
    return String(copy[..<gap.upperBound]) + text
  }

  static func pullWrites(
    local: [String: StoredNote], rows: [NoteRow], key: SymmetricKey, timeZone: TimeZone,
    newID: () -> String
  ) throws -> [NoteWrite] {
    var writes: [NoteWrite] = []
    var named: Set<String> = []
    for row in rows {
      // Each row is decided against the note as it was read, which a second row of it would not find
      guard named.insert(row.id).inserted else {
        throw RuledOutAnswer.pageNamingANoteTwice(note: row.id)
      }
      guard let read = local[row.id] else {
        guard case .live(let blob) = row.content else { continue }
        writes.append(
          .insert(
            id: row.id, try content(of: blob, row: row, key: key), base: row.versions,
            editedAt: row.updatedAt))
        continue
      }
      // The push of one that waits meets the row. A delete of a note on no version leaves nothing to push, so that one
      // meets it here
      guard read.waiting == .no || read.base.isEmpty else { continue }
      let write = try write(over: read, row: row, key: key, timeZone: timeZone, newID: newID)
      if case .change(_, .stand(on: read.base), nil) = write { continue }
      writes.append(write)
    }
    return writes
  }

  private static func content(of blob: Data, row: NoteRow, key: SymmetricKey) throws(SyncEnd)
    -> Content
  {
    do {
      return NotesCrypto.isLockedNote(blob)
        ? .locked(try NotesCrypto.decryptLockedNote(blob, id: row.id, key: key))
        : .text(try NotesCrypto.decryptNote(blob, id: row.id, key: key))
    } catch {
      throw .undecryptable(id: row.id, versions: row.versions, editedAt: row.updatedAt)
    }
  }

  /// Where the pull of a run on `epoch` begins: a numbering is one start's, and a new one is walked from 0.
  static func firstSince(epoch: String, point: PullPoint?) -> Int {
    guard let point, point.epoch == epoch else { return 0 }
    return point.resume
  }

  static func plan(for page: ChangesResponse, since: Int, point: PullPoint?) -> PagePlan {
    let beginsWalk = page.epoch != point?.epoch
    if page.next < since || (page.hasMore && page.next == since) { return .doesNotGoOn }
    // The server gives the point it was asked from where nothing is left, so another one would pass over rows, for ever
    // where each such page says that more follow
    if page.notes.isEmpty, page.next != since { return .doesNotGoOn }
    guard beginsWalk || point?.isWalking == true else { return .apply(nil) }
    return .apply(
      WalkPage(ids: page.notes.map(\.id), isFirst: beginsWalk, isLast: !page.hasMore))
  }
}
