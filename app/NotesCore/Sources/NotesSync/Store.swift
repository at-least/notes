public import Foundation
import NotesAPI
public import NotesCrypto
public import NotesLog
import OneSQLite

private let storeLog = Log(.store)

/// A note id with a capital: the server takes lowercase ids alone, and the id in a blob's authenticated data must be
/// the one on the wire.
public struct NoteIDNotLowercase: ErrorForTheLog, Equatable {
  public let id: String

  public init(id: String) {
    self.id = id
  }

  public var lineInTheLog: LogLine {
    "a new note was given the id \(id: id), and an id is a UUID in small letters: look at what made it"
  }
}

/// The columns of a note's row that hold JSON.
enum SyncColumn: Equatable {
  case base
  case sent
}

enum LocalStoreError: ErrorForTheLog, Equatable {
  /// A file that is not of this build's form, by its number (`PRAGMA user_version`): an earlier app's or a later build's.
  case otherForm(file: URL, version: Int)
  case noRevisionCounter
  /// A page's write was decided on a note that its own transaction does not find: on none, or one of another revision or base.
  case pageWriteFoundNoNote(id: String)
  /// A column of a note's row does not hold what this store writes there: nothing says what a text of `length` bytes that
  /// came there otherwise is, so nothing of it is kept.
  case damagedColumn(SyncColumn, id: String, length: Int)
  /// The rows of `sync_state` that say where the pull stands are written together, and one of them is not as it was written.
  case damagedPullPoint(row: LogLine, found: LogLine, wanted: LogLine)

  var lineInTheLog: LogLine {
    switch self {
    case .otherForm(let file, let version):
      "the store file \(path: file) is of form \(version), and this build reads form \(LocalStore.fileVersion) alone: open it with the build that made it, or move it, and the files beside it named as it is with -wal and -shm after, to another folder, and the app makes a new one"
    case .noRevisionCounter:
      "sync_state holds no \"\(revisionKey)\", which is written as the store file is made"
    case .pageWriteFoundNoNote(let id):
      "the page's write to note \(id: id) found no such row, though it was decided on the note as the same transaction read it: nothing of the page is written; look at what decided it (SyncDecisions.pullWrites)"
    case .damagedColumn(.base, let id, let length):
      "the table notes of the store file is damaged in the column base of note \(id: id): it holds a text of \(length) bytes, and is to hold a JSON object of epochs, each with a whole number from 1; look at what wrote it (LocalStore)"
    case .damagedColumn(.sent, let id, let length):
      "the table notes of the store file is damaged in the column sent of note \(id: id): it holds a text of \(length) bytes, and is to hold a JSON list of texts, the hashes of the blobs that were put; look at what wrote it (LocalStore)"
    case .damagedPullPoint(let row, let found, let wanted):
      "the table sync_state of the store file holds \(found) in its row \(row), and is to hold \(wanted) there: nothing was pulled; DELETE FROM sync_state WHERE key IN ('\(resumeKey)', '\(epochKey)', '\(resyncKey)') has the next sync pull every note again from the beginning, and takes nothing that is on this device"
    }
  }
}

private let noteColumns: SQL =
  "id, text, blob, edited_at, base, deleted, waiting, sent, typed_copy, revision"

/// What a `Note` holds: the list is read again and again, and decodes no column of the sync's.
private let livingColumns: SQL = "id, text, blob, edited_at, waiting"

private let resumeKey: StaticString = "resume"
private let epochKey: StaticString = "epoch"
private let resyncKey: StaticString = "resync"
/// How many puts of one note that got no answer are remembered, the newest. A save forgotten that way is met as another
/// device's text would be: it costs no text but a conflict copy, a plain one where the save was of a text that was locked
/// since.
let sentKept = 100
/// The last revision a write took: kept apart from the rows, so a removed row's revision is never taken again.
private let revisionKey: StaticString = "revision"

private let schema: [SQL] = [
  """
  CREATE TABLE notes (
    id        TEXT PRIMARY KEY,
    text      TEXT,
    blob      BLOB,
    edited_at INTEGER NOT NULL,
    base      TEXT NOT NULL,
    deleted   INTEGER NOT NULL,
    waiting   TEXT NOT NULL CHECK (waiting IN ('no', 'edited', 'rewrapped', 'lost')),
    sent      TEXT NOT NULL,
    typed_copy TEXT,
    revision  INTEGER NOT NULL,
    CHECK (typed_copy IS NULL OR blob IS NOT NULL),
    CHECK (
      (deleted = 1 AND text IS NULL AND blob IS NULL)
      OR (deleted = 0 AND (text IS NULL) != (blob IS NULL))
    )
  )
  """,
  "CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
  "CREATE TABLE resync_seen (id TEXT PRIMARY KEY)",
  "CREATE INDEX notes_list ON notes(deleted, edited_at DESC)",
  "CREATE INDEX notes_push ON notes(edited_at, id) WHERE waiting != 'no'",
]
extension StoredNote.Body {
  /// The row's `text`, `blob` and `deleted` columns.
  fileprivate var columns: (text: SQL, blob: SQL, deleted: SQL) {
    let text: SQL
    let blob: SQL
    let deleted: SQL
    switch self {
    case .living(.text(let value)):
      text = "\(value)"
      blob = "\(Data?.none)"
      deleted = "\(0)"
    case .living(.locked(let value)):
      text = "\(String?.none)"
      blob = "\(value.bytes)"
      deleted = "\(0)"
    case .deleted:
      text = "\(String?.none)"
      blob = "\(Data?.none)"
      deleted = "\(1)"
    }
    return (text, blob, deleted)
  }
}

public final class LocalStore: Sendable {
  /// 1 is the earlier app's, whose files this one never reads.
  fileprivate static let fileVersion = 2

  let database: SQLiteDatabase

  private init(database: SQLiteDatabase) {
    self.database = database
  }

  /// Opens the store file at `path`, creating it when missing. What a program that ended too soon left in the files is
  /// cleared (`clearRemovedTexts`).
  ///
  /// Where it throws the file is closed by then, and the caller may open, move or remove it at once. It is not where a file of
  /// the store was lost or found damaged meanwhile, which a line of the log says: the connection that writes stays open until the
  /// app ends then, and another open of the path stands beside it.
  public static func open(path: URL) async throws -> LocalStore {
    let database = try SQLiteDatabase(path: path.path, file: .madeIfMissing)
    let store = LocalStore(database: database)
    do {
      try await prepare(database, at: path)
    } catch {
      // The caller has to be told why the store does not open, also where it was not closed, which the log has
      _ = await store.close()
      throw error
    }
    await store.clearRemovedTexts()
    return store
  }

  /// Makes the schema in a file that holds nothing; one of another form is refused before anything is written to it. The
  /// look and the making are one write, so that nothing another opening of the file makes comes between.
  static func prepare(_ database: SQLiteDatabase, at path: URL) async throws {
    try await database.write { tx in
      let version: Int = try tx.value("PRAGMA user_version") ?? 0
      if version == fileVersion { return }
      let holdsNothing: Bool =
        try tx.value("SELECT NOT EXISTS (SELECT 1 FROM sqlite_master)") ?? false
      guard version == 0, holdsNothing else {
        throw LocalStoreError.otherForm(file: path, version: version)
      }
      for statement in schema { try tx.execute(statement) }
      try setSyncValue(revisionKey, to: "0", in: tx)
      try tx.execute("PRAGMA user_version = \(literal: fileVersion)")
    }
  }

  /// Takes every text that a write awaited before this call replaced or removed out of the store's files; writes wait
  /// meanwhile, and it waits for the reads that have begun. A failure is logged and not thrown: those writes stand, and the
  /// next call takes out what this one left, but where a file of the store is lost or damaged.
  public func clearRemovedTexts() async {
    do {
      try await database.emptyWriteAheadLog()
    } catch {
      storeLog.error(Self.removedTextsAreLeft(by: error))
    }
  }

  /// The line of the log for a clear that failed by `error`.
  static func removedTextsAreLeft(by error: any Error) -> LogLine {
    let until: LogLine =
      switch error {
      case SQLiteError.filesAreLost:
        "and no lock, sync or launch clears them while a file of the store is lost"
      case SQLiteError.failed(let failure) where failure.isOfDamagedFiles:
        "and no lock or sync clears them while the app runs, as a file of the store is damaged"
      default: "until the next lock, sync or launch clears them"
      }
    return
      "the text of a note locked or deleted may still be read in the store's files, \(until): \(error)"
  }

  /// Returns true once the file is no longer open here; a call made after it throws `SQLiteError.closed`. It returns false, and
  /// says why in the log, where a file of the store is lost or damaged, or where the system does not say whether one is lost: the
  /// store is open as before then, and nothing of it was written or deleted. A store never closed closes some time after its last
  /// reference goes, under the same condition.
  public func close() async -> Bool {
    let answer = await database.close()
    guard answer != .closed else { return true }
    storeLog.error("the local store was not closed: \(answer)")
    return false
  }

  public func notes() async throws -> [Note] {
    try await database.read { tx in
      try tx.rows(
        "SELECT \(sql: livingColumns) FROM notes WHERE deleted = 0 ORDER BY edited_at DESC, id"
      )
      .map(readLiving)
    }
  }

  public func note(id: String) async throws -> Note? {
    try await storedNote(id: id)?.note
  }

  func storedNote(id: String) async throws -> StoredNote? {
    try await database.read { tx in try readNote(id, in: tx) }
  }

  public func createNote(id: String, text: String, now: Int) async throws {
    try await database.write { tx in
      try insert(
        tx, id: id, body: .living(.text(text)), editedAt: now, base: .none, waiting: .edited,
        sent: [], typedCopy: nil)
    }
  }

  /// Writes the text an edit left into its note, and says what else that took.
  ///
  /// `typedOver` is what the store last held of the note as the editor knew it. Where a living row holds another content by
  /// now, one that a pull wrote and the editor did not show, both stay, as two edits that meet at a push do: the note
  /// takes the text, on the versions the row stands on, and what the row held becomes a conflict copy, its first line dated
  /// in `timeZone`. What was typed into a plain note does not take another device's lock off it: the text goes into a copy
  /// of its own then, one for all that is typed over that lock; and so does what was typed into an open locked note,
  /// sealed under its key, where the row holds a lock of a form this build does not know by now. A row that is gone or
  /// deleted is there again with the text where `bringsBack`, which another device's delete and a discard of the empty
  /// note ask for, and the person's own delete does not. An edit that left no text brings no note back, and is copied
  /// nowhere from a note locked elsewhere; over another content than the editor showed it is an edit as any other, and
  /// that content becomes a copy.
  public func writeEdit(
    id: String, _ typed: TypedText, typedOver: Content, bringsBack: Bool, now: Int,
    timeZone: TimeZone
  ) async throws -> EditAnswer {
    let answer = try await database.write { tx -> EditAnswer in
      let row = try readNote(id, in: tx)
      let living: Content? = if case .living(let content) = row?.body { content } else { nil }
      if case .locked(let lock) = living, let row, let locked = row.note,
        typed.isPlain || !lock.isOfAKnownForm
      {
        guard !typed.text.isEmpty else { return .notWritten(.locked) }
        return .keptInCopy(
          id: try keepTyped(tx, typed, over: typedOver, inTheCopyOf: row, timeZone: timeZone),
          beside: locked)
      }
      if living == nil, typed.text.isEmpty || !bringsBack {
        return .notWritten(row == nil ? .gone : .deleted)
      }
      let (content, key) = try typed.sealed(over: living)
      if row != nil {
        let columns = StoredNote.Body.living(content).columns
        try tx.execute(
          """
          UPDATE notes SET text = \(sql: columns.text), blob = \(sql: columns.blob), deleted = 0, waiting = 'edited',
            revision = \(nextRevision(tx)), edited_at = \(now) WHERE id = \(id)
          """)
      } else {
        // On no version: its push meets the deleted row on the server and moves the note onto that one's versions
        try insert(
          tx, id: id, body: .living(content), editedAt: now, base: .none, waiting: .edited,
          sent: [], typedCopy: nil)
      }
      guard let written = try readNote(id, in: tx)?.note else {
        stopTheProgram("the row of note \(id: id) is gone in the write that wrote it")
      }
      guard let row, let living else { return .broughtBack(written, under: key) }
      guard living != typedOver, living != .text(typed.text) else {
        return .written(written, under: key, replacedIn: nil)
      }
      let copy = try insertConflictCopy(
        tx, of: living, metIn: content, editedAt: row.updatedAt, timeZone: timeZone)
      return .written(written, under: key, replacedIn: copy.id)
    }
    switch answer {
    case .written(_, _, replacedIn: let copyID?):
      storeLog.log(
        "note \(id: id) was typed over a content its row no longer held: conflict copy \(id: copyID) holds what the row did"
      )
    case .keptInCopy(let copyID, beside: _):
      storeLog.log(
        "note \(id: id) was locked elsewhere before what was typed into it was written: conflict copy \(id: copyID) holds the typed text"
      )
    case .broughtBack:
      storeLog.log(
        "note \(id: id) was deleted elsewhere, or discarded here as empty, before what was typed into it was written: the note is back with the typed text"
      )
    case .written(_, _, replacedIn: nil), .notWritten:
      break
    }
    return answer
  }

  /// Seals a living plain note's text into a locked blob, or, where another device locked the note, the copy that holds
  /// what was typed into it here, while nobody wrote that one since. The text can be read in the store's files until `clearRemovedTexts`.
  ///
  /// The `seal` runs inside the write, with the writer held until it returns: it must not touch the store.
  public func sealPlainNote(id: String, now: Int, seal: @Sendable (String) throws -> LockedNote)
    async throws -> PlainNoteSeal
  {
    try await database.write { tx in
      guard let row = try readNote(id, in: tx), let note = row.note else {
        return .nothingToSeal(locked: nil)
      }
      guard note.isLocked else {
        return try writeSeal(tx, of: note, now: now, beside: nil, seal: seal)
      }
      guard let copy = try plainTypedCopy(of: row, in: tx) else {
        return .nothingToSeal(locked: note)
      }
      return try writeSeal(tx, of: copy, now: now, beside: note, seal: seal)
    }
  }

  /// The note `id` where it is locked and the copy of what was typed into it here stands plain, as it was written here: what a `sealPlainNote` that
  /// did not land leaves over another device's lock.
  public func noteLockedBesideItsPlainTyping(id: String) async throws -> Note? {
    try await database.read { tx in
      guard let row = try readNote(id, in: tx), let note = row.note, note.isLocked,
        try plainTypedCopy(of: row, in: tx) != nil
      else { return nil }
      return note
    }
  }

  /// Writes each re-wrap whose row still holds its expected blob, and answers those rows as they are then. A re-wrap under
  /// another password edits nothing: each row keeps its edit date and its place in the list.
  public func rewrapLockedBlobs(_ changes: [BlobChange]) async throws -> [Note] {
    try await database.write { tx in try rewrap(changes, in: tx) }
  }

  /// The same, and answers the ids of the locked notes it left as they were too, read in the same transaction: a note is
  /// either among the ones rewrapped, among the others, or was not locked as the write ended.
  public func rewrapLockedBlobsAnsweringTheOthers(_ changes: [BlobChange]) async throws -> (
    rewrapped: [Note], others: [String]
  ) {
    try await database.write { tx in
      let rewrapped = try rewrap(changes, in: tx)
      let ids = Set(rewrapped.map(\.id))
      return (rewrapped, try readLockedIDs(tx).filter { !ids.contains($0) })
    }
  }

  public func lockedNoteIDs() async throws -> [String] {
    try await database.read { tx in try readLockedIDs(tx) }
  }

  /// Deletes a living note that holds `shown`, what the screen showed of it as the person deleted it, and answers what
  /// `restore` brings back. One that holds another content by now was changed since on another device: it stays, and
  /// nothing is written.
  public func deleteNote(id: String, shown: Content, now: Int) async throws -> DeleteAnswer {
    try await database.write { tx in
      guard let row = try readNote(id, in: tx), let note = row.note else { return .notThere }
      guard note.content == shown else { return .changed(note) }
      try delete(tx, row, now: now)
      return .deleted(
        DeletedNote(
          id: id, content: note.content, updatedAt: row.updatedAt, base: row.base, sent: row.sent,
          typedCopy: row.typedCopy))
    }
  }

  public func discardEmptyNote(id: String, now: Int) async throws -> Bool {
    try await database.write { tx in
      guard let note = try readNote(id, in: tx), note.body == .living(.text("")) else {
        return false
      }
      try delete(tx, note, now: now)
      return true
    }
  }

  /// Brings back what a delete took, to go up. Where the note is there again by now, with another content, that one stands
  /// and the undone one becomes a conflict copy, its first line dated in `timeZone`: nothing says whether the one was made
  /// from the other.
  @discardableResult
  public func restore(_ deleted: DeletedNote, timeZone: TimeZone) async throws -> UndoAnswer {
    let answer = try await database.write { tx -> UndoAnswer in
      if let living = try readNote(deleted.id, in: tx)?.note {
        if living.content == deleted.content {
          if let copy = deleted.typedCopy {
            try tx.execute("UPDATE notes SET typed_copy = \(copy.column) WHERE id = \(deleted.id)")
          }
          return .isThereAlready
        }
        return .keptInCopy(
          id: try insertConflictCopy(
            tx, of: deleted.content, metIn: living.content, editedAt: deleted.updatedAt,
            timeZone: timeZone
          ).id)
      }
      try tx.execute("DELETE FROM notes WHERE id = \(deleted.id)")
      try insert(
        tx, id: deleted.id, body: .living(deleted.content), editedAt: deleted.updatedAt,
        base: deleted.base, waiting: .edited, sent: deleted.sent, typedCopy: deleted.typedCopy)
      return .broughtBack
    }
    if case .keptInCopy(let copyID) = answer {
      storeLog.log(
        "note \(id: deleted.id) was there again before its delete was undone: conflict copy \(id: copyID) holds what the delete took"
      )
    }
    return answer
  }

  /// The notes never uploaded first, so that a conflict copy is on the server before the note it was made from replaces its
  /// text there; then the oldest edit first.
  func waitingNoteIDs() async throws -> [String] {
    try await database.read { tx in
      try tx.values(
        "SELECT id FROM notes WHERE waiting != 'no' ORDER BY base != \(SavedVersions.none.json), edited_at, id"
      )
    }
  }

  /// Writes the hash of the blob that the put of note `id` is about to send into its `sent`, and gives the note as it stands
  /// and what it was sealed into; nil where it is gone.
  ///
  /// The `seal` runs inside the write, with the writer held until it returns: it must not touch the store. Read before,
  /// the note could be typed into since and be left to the next run, and one that is to go up after it would go first.
  func recordSending(of id: String, seal: @Sendable (StoredNote) throws -> NoteContent) async throws
    -> (note: StoredNote, content: NoteContent, hash: SentHash?)?
  {
    try await database.write { tx in
      guard let note = try readNote(id, in: tx) else { return nil }
      let content = try seal(note)
      guard case .live(let blob) = content else { return (note, content, nil) }
      let hash = SentHash(of: blob)
      try setSent(Array((note.sent + [hash]).suffix(sentKept)), of: id, in: tx)
      guard let remembering = try readNote(id, in: tx) else {
        stopTheProgram("the row of note \(id: id) is gone in the write that wrote it")
      }
      return (remembering, content, hash)
    }
  }

  /// Takes out the hash of a blob the server refused, whatever the app wrote since.
  func forgetSending(_ hash: SentHash, of id: String) async throws {
    try await database.write { tx in
      guard let row = try readNote(id, in: tx) else { return }
      try setSent(row.sent.filter { $0 != hash }, of: id, in: tx)
    }
  }

  /// Nil before the first page landed, where none of the three rows is there.
  func pullPoint() async throws -> PullPoint? {
    try await database.read { tx in
      var state: [String: String] = [:]
      for row in try tx.rows("SELECT key, value FROM sync_state") {
        let key: String = try row["key"]
        state[key] = try row["value"]
      }
      if [resumeKey, epochKey, resyncKey].allSatisfy({ state[$0.description] == nil }) {
        return nil
      }
      // A damaged row can hold any text, so the length of it alone is shown
      func read<Value>(
        _ key: StaticString, _ wanted: LogLine, as value: (String) -> Value?
      ) throws(LocalStoreError) -> Value {
        guard let held = state[key.description] else {
          throw .damagedPullPoint(row: "\(key)", found: "nothing", wanted: wanted)
        }
        guard let value = value(held) else {
          throw .damagedPullPoint(row: "\(key)", found: "\(lengthOf: held)", wanted: wanted)
        }
        return value
      }
      return PullPoint(
        resume: try read(resumeKey, "a whole number from 0") {
          text in
          // As it is written: "+3" and "03" are no number of this app's
          Int(text).flatMap { $0 >= 0 && String($0) == text ? $0 : nil }
        },
        epoch: try read(epochKey, WireForm.epoch) { WireForm.isEpoch($0) ? $0 : nil },
        isWalking: try read(resyncKey, "0 or 1") { ["0": false, "1": true][$0] })
    }
  }

  /// Whether the write landed, its copy with it: an app write made meanwhile leaves both unwritten.
  func writePushAnswer(_ write: NoteWrite) async throws -> Bool {
    try await database.write { tx in try apply(write, in: tx) }
  }

  /// The pull point the page wrote, its writes, and the number of notes swept as lost at a walk's end.
  ///
  /// `decide` is given the notes here that the page names, by id, and runs inside the write, with the writer held until it
  /// returns: it must not touch the store. Decided before, a row could meet a note the app put there since, and be passed
  /// over for good.
  @discardableResult
  func writePullPage(
    naming ids: [String], resume: Int, epoch: String, walk: WalkPage?,
    decide: @Sendable ([String: StoredNote]) throws -> [NoteWrite]
  ) async throws -> (point: PullPoint, writes: [NoteWrite], swept: Int) {
    try await database.write { tx in
      let writes = try decide(try readNotes(ids, in: tx))
      for write in writes where try !apply(write, in: tx) {
        throw LocalStoreError.pageWriteFoundNoNote(id: write.noteID)
      }
      var swept = 0
      if let walk {
        if walk.isFirst { try tx.execute("DELETE FROM resync_seen") }
        try recordSeen(walk.ids, in: tx)
        if walk.isLast { swept = try sweep(tx) }
      }
      let point = PullPoint(resume: resume, epoch: epoch, isWalking: walk?.isLast == false)
      try setSyncValue(resumeKey, to: String(resume), in: tx)
      try setSyncValue(epochKey, to: epoch, in: tx)
      try setSyncValue(resyncKey, to: point.isWalking ? "1" : "0", in: tx)
      return (point, writes, swept)
    }
  }
}

// MARK: - Statements

private func readNote(_ row: SQLiteRow) throws -> StoredNote {
  let deleted: Int = try row["deleted"]
  let id: String = try row["id"]
  return StoredNote(
    id: id, body: deleted == 1 ? .deleted : .living(try readContent(row)),
    updatedAt: try row["edited_at"],
    base: try readBase(row, of: id), waiting: try readWaiting(row),
    sent: try readSent(row, of: id),
    typedCopy: (try row["typed_copy"] as String?).map(TypedCopy.init(column:)),
    revision: try row["revision"])
}

private func readBase(_ row: SQLiteRow, of id: String) throws -> SavedVersions {
  let base: String = try row["base"]
  do {
    return try SavedVersions(json: base)
  } catch {
    throw LocalStoreError.damagedColumn(.base, id: id, length: base.utf8.count)
  }
}

private func readSent(_ row: SQLiteRow, of id: String) throws -> [SentHash] {
  let sent: String = try row["sent"]
  do {
    return try JSONDecoder().decode([SentHash].self, from: Data(sent.utf8))
  } catch {
    throw LocalStoreError.damagedColumn(.sent, id: id, length: sent.utf8.count)
  }
}

/// Of a living note's row.
private func readContent(_ row: SQLiteRow) throws -> Content {
  if let blob: Data = try row["blob"] { return .locked(LockedNote(bytes: blob)) }
  return .text(try row["text"])
}

private func readWaiting(_ row: SQLiteRow) throws -> Waiting {
  let name: String = try row["waiting"]
  guard let waiting = Waiting(rawValue: name) else {
    stopTheProgram(
      "the table's CHECK let a text of \(name.utf8.count) bytes that names no such state into the column waiting"
    )
  }
  return waiting
}

/// A row of `livingColumns`.
private func readLiving(_ row: SQLiteRow) throws -> Note {
  Note(
    id: try row["id"], content: try readContent(row), updatedAt: try row["edited_at"],
    isWaiting: try readWaiting(row) != .no)
}

private func readNote(_ id: String, in tx: SQLiteReadTx) throws -> StoredNote? {
  try tx.row("SELECT \(sql: noteColumns) FROM notes WHERE id = \(id)").map(readNote)
}

private func readNotes(_ ids: [String], in tx: SQLiteReadTx) throws -> [String: StoredNote] {
  guard !ids.isEmpty else { return [:] }
  let found = try tx.rows("SELECT \(sql: noteColumns) FROM notes WHERE id IN (\(ids))").map(
    readNote)
  return Dictionary(found.map { ($0.id, $0) }) { note, _ in
    stopTheProgram("two rows of the table notes are of note \(id: note.id), its primary key")
  }
}

private func readLockedIDs(_ tx: SQLiteReadTx) throws -> [String] {
  try tx.values("SELECT id FROM notes WHERE blob IS NOT NULL ORDER BY edited_at DESC, id")
}

private func delete(_ tx: SQLiteWriteTx, _ note: StoredNote, now: Int) throws {
  // A put that got no answer may have made the note on the server
  if note.base.isEmpty, note.sent.isEmpty {
    try tx.execute("DELETE FROM notes WHERE id = \(note.id)")
  } else {
    let revision = try nextRevision(tx)
    try tx.execute(
      """
      UPDATE notes SET deleted = 1, text = NULL, blob = NULL, typed_copy = NULL, waiting = 'edited', revision = \(revision),
        edited_at = \(now) WHERE id = \(note.id)
      """)
  }
}

/// The revision the next write of a content takes: one past every revision taken before, removed rows' included.
private func nextRevision(_ tx: SQLiteWriteTx) throws -> Int {
  let last: Int? = try tx.value(
    "SELECT CAST(value AS INTEGER) FROM sync_state WHERE key = \(revisionKey.description)")
  guard let last else { throw LocalStoreError.noRevisionCounter }
  try setSyncValue(revisionKey, to: String(last + 1), in: tx)
  return last + 1
}

private func setSent(_ hashes: [SentHash], of id: String, in tx: SQLiteWriteTx) throws {
  let list = String(decoding: try JSONEncoder().encode(hashes), as: UTF8.self)
  try tx.execute("UPDATE notes SET sent = \(list) WHERE id = \(id)")
}

/// Every new note is written here (a restore brings back an id this wrote), so a note's id is lowercase; answers the
/// revision it took.
@discardableResult
private func insert(
  _ tx: SQLiteWriteTx, id: String, body: StoredNote.Body, editedAt: Int, base: SavedVersions,
  waiting: Waiting, sent: [SentHash], typedCopy: TypedCopy?
) throws -> Int {
  guard id == id.lowercased() else { throw NoteIDNotLowercase(id: id) }
  let columns = body.columns
  let sentList = String(decoding: try JSONEncoder().encode(sent), as: UTF8.self)
  let revision = try nextRevision(tx)
  try tx.execute(
    """
    INSERT INTO notes (id, text, blob, deleted, edited_at, base, waiting, sent, typed_copy, revision)
      VALUES (\(id), \(sql: columns.text), \(sql: columns.blob), \(sql: columns.deleted), \(editedAt),
              \(base.json), \(waiting.rawValue), \(sentList), \(typedCopy?.column), \(revision))
    """)
  return revision
}

/// Applies one sync write; false when an app write made meanwhile kept it from landing.
private func apply(_ write: NoteWrite, in tx: SQLiteWriteTx) throws -> Bool {
  let read: StoredNote
  let edit: Edit
  let copy: ConflictCopy?
  switch write {
  case .insert(let id, let content, let base, let editedAt):
    try insert(
      tx, id: id, body: .living(content), editedAt: editedAt, base: base, waiting: .no, sent: [],
      typedCopy: nil)
    return true
  case .change(let readBefore, let decided, let copyToInsert):
    (read, edit, copy) = (readBefore, decided, copyToInsert)
  }
  /// Every write that lands answers the note's puts, so it empties `sent`.
  func set(_ setting: SQL) throws -> Bool {
    try tx.execute(
      "UPDATE notes SET \(sql: setting), sent = '[]' WHERE id = \(read.id) AND revision = \(read.revision)"
    ) == 1
  }
  /// The base alone, wherever the app wrote since the read, on a row that still stands on the base that was put; false
  /// where it stands on another by now, or is gone.
  func moveBase(onto versions: SavedVersions) throws -> Bool {
    guard try readNote(read.id, in: tx)?.base == read.base else { return false }
    try tx.execute(
      "UPDATE notes SET base = \(versions.json), sent = '[]' WHERE id = \(read.id)")
    return true
  }
  func remove() throws -> Bool {
    try tx.execute("DELETE FROM notes WHERE id = \(read.id) AND revision = \(read.revision)") == 1
  }
  let landed: Bool
  switch edit {
  case .accepted(let versions):
    landed =
      read.body == .deleted ? try remove() : try set("base = \(versions.json), waiting = 'no'")
    if !landed { _ = try moveBase(onto: versions) }
  case .ownSave(let versions):
    landed = try moveBase(onto: versions)
  case .stand(let versions):
    landed = try set("base = \(versions.json), waiting = 'no'")
  case .keep(let versions, let waiting):
    landed = try set("base = \(versions.json), waiting = \(waiting.rawValue)")
  case .take(let content, let versions, let editedAt):
    let columns = StoredNote.Body.living(content).columns
    // A lock leaves the record of the copy that holds what was typed here, and a text ends it
    let typedCopy: SQL =
      switch content {
      case .text: "NULL"
      case .locked: "typed_copy"
      }
    landed = try set(
      """
      text = \(sql: columns.text), blob = \(sql: columns.blob), deleted = \(sql: columns.deleted),
        edited_at = \(editedAt), base = \(versions.json), waiting = 'no', typed_copy = \(sql: typedCopy),
        revision = \(nextRevision(tx))
      """)
  case .remove:
    landed = try remove()
  }
  guard landed else { return false }
  if let copy {
    let revision = try insert(
      tx, id: copy.id, body: .living(copy.content), editedAt: copy.editedAt, base: .none,
      waiting: .edited, sent: [], typedCopy: nil)
    // What was typed here before the lock that the note took is in this one
    if case .take(.locked, _, _) = edit {
      try record(TypedCopy(id: copy.id, revision: revision), of: read.id, in: tx)
    }
  }
  return true
}

private func record(_ copy: TypedCopy, of locked: String, in tx: SQLiteWriteTx) throws {
  try tx.execute("UPDATE notes SET typed_copy = \(copy.column) WHERE id = \(locked)")
}

/// The copy that holds what was typed into the locked note of `row`, while it is as this device wrote it: one that the
/// person or a sync wrote since is the person's, and neither typed on in nor locked by a press on another note.
private func typedCopy(of row: StoredNote, in tx: SQLiteReadTx) throws -> Note? {
  guard let named = row.typedCopy, let copy = try readNote(named.id, in: tx),
    named.isAsWritten(copy)
  else { return nil }
  return copy.note
}

/// The same, where it is not locked itself.
private func plainTypedCopy(of row: StoredNote, in tx: SQLiteReadTx) throws -> Note? {
  try typedCopy(of: row, in: tx).flatMap { $0.isLocked ? nil : $0 }
}

private func writeSeal(
  _ tx: SQLiteWriteTx, of note: Note, now: Int, beside locked: Note?,
  seal: (String) throws -> LockedNote
) throws -> PlainNoteSeal {
  guard case .text(let text) = note.content else {
    stopTheProgram("the locked note \(id: note.id) was given to the seal of a plain one")
  }
  let blob = try seal(text)
  try tx.execute(
    """
    UPDATE notes SET text = NULL, blob = \(blob.bytes), waiting = 'edited', revision = \(nextRevision(tx)),
      edited_at = \(now) WHERE id = \(note.id)
    """)
  guard let sealed = try readNote(note.id, in: tx)?.note else {
    stopTheProgram("the row of note \(id: note.id) is gone in the write that sealed it")
  }
  return .sealed(sealed, text: text, beside: locked)
}

/// Writes what was typed into the note that another device's lock now stands in into the copy that holds what was typed
/// before it, or into a new one, which the row of the note names from then on; answers the copy's id.
///
/// A copy that is not as this device wrote it stays as it is, and so does one whose text is not `typedOver`, what was typed
/// before.
private func keepTyped(
  _ tx: SQLiteWriteTx, _ typed: TypedText, over typedOver: Content, inTheCopyOf locked: StoredNote,
  timeZone: TimeZone
) throws -> String {
  guard let lock = locked.note?.content else {
    stopTheProgram("the deleted note \(id: locked.id) was given as a locked one")
  }
  if let copy = try typedCopy(of: locked, in: tx),
    let rewritten = try typed.goingOn(in: copy.content, over: typedOver)
  {
    let columns = StoredNote.Body.living(rewritten).columns
    let revision = try nextRevision(tx)
    try tx.execute(
      """
      UPDATE notes SET text = \(sql: columns.text), blob = \(sql: columns.blob), waiting = 'edited',
        revision = \(revision) WHERE id = \(copy.id)
      """)
    try record(TypedCopy(id: copy.id, revision: revision), of: locked.id, in: tx)
    return copy.id
  }
  let copy = try insertConflictCopy(
    tx, of: typed.sealed(over: lock).content, metIn: lock, editedAt: locked.updatedAt,
    timeZone: timeZone)
  try record(copy, of: locked.id, in: tx)
  return copy.id
}

/// A new note, to go up, for a content that another one keeps out of its note; answers it as it was written.
private func insertConflictCopy(
  _ tx: SQLiteWriteTx, of copied: Content, metIn note: Content, editedAt: Int, timeZone: TimeZone
) throws -> TypedCopy {
  let id = UUID().uuidString.lowercased()
  let content = SyncDecisions.conflictCopy(
    of: copied, metIn: note, editedAt: editedAt, timeZone: timeZone)
  let revision = try insert(
    tx, id: id, body: .living(content), editedAt: editedAt, base: .none, waiting: .edited, sent: [],
    typedCopy: nil)
  return TypedCopy(id: id, revision: revision)
}

private func recordSeen(_ ids: [String], in tx: SQLiteWriteTx) throws {
  for id in ids {
    try tx.execute("INSERT OR REPLACE INTO resync_seen (id) VALUES (\(id))")
  }
}

private func sweep(_ tx: SQLiteWriteTx) throws -> Int {
  let swept = try tx.execute(
    """
    UPDATE notes SET waiting = 'lost'
    WHERE deleted = 0 AND base != \(SavedVersions.none.json) AND waiting = 'no'
      AND id NOT IN (SELECT id FROM resync_seen)
    """)
  try tx.execute("DELETE FROM resync_seen")
  return swept
}

private func setSyncValue(_ key: StaticString, to value: String, in tx: SQLiteWriteTx) throws {
  try tx.execute(
    "INSERT INTO sync_state (key, value) VALUES (\(key.description), \(value)) ON CONFLICT(key) DO UPDATE SET value = excluded.value"
  )
}

private func rewrap(_ changes: [BlobChange], in tx: SQLiteWriteTx) throws -> [Note] {
  var written: [Note] = []
  for change in changes {
    // An edit that waits stays an edit
    let changed = try tx.execute(
      """
      UPDATE notes SET blob = \(change.blob.bytes), revision = \(nextRevision(tx)),
        waiting = CASE waiting WHEN 'edited' THEN 'edited' ELSE 'rewrapped' END
        WHERE id = \(change.id) AND blob = \(change.expected.bytes)
      """)
    if changed == 1, let row = try readNote(change.id, in: tx)?.note {
      written.append(row)
    }
  }
  return written
}

/// A locked note's blob and the key its text is sealed under.
public struct OpenLock: Equatable, Sendable {
  public let blob: LockedNote
  public let key: LockedNoteKey

  public init(blob: LockedNote, key: LockedNoteKey) {
    self.blob = blob
    self.key = key
  }
}

/// The text an edit left, and what it was typed into.
public enum TypedText: Sendable, NotShown {
  case plain(String)
  /// Sealed under the key of `open`, the open copy as it is by now, where the row holds the blob it was opened from; else
  /// under the key of the note that it was typed into.
  case openLocked(String, under: LockedNoteKey, open: OpenLock?)

  var text: String {
    switch self {
    case .plain(let text), .openLocked(let text, _, _): text
    }
  }

  var isPlain: Bool {
    if case .plain = self { true } else { false }
  }

  /// The conflict copy that holds `copy` with this typed on in it; nil where what it holds is not `typedOver`.
  func goingOn(in copy: Content, over typedOver: Content) throws -> Content? {
    switch (self, copy) {
    case (.plain(let text), .text(let copied)):
      guard case .text(let held) = typedOver else { return nil }
      return SyncDecisions.conflictCopyText(copied, holding: held, takes: text).map(Content.text)
    case (.openLocked(let text, let key, _), .locked(let copied)):
      switch typedOver {
      case .locked(let held):
        // A push or a pull made the copy, of the blob that was open
        guard held.asConflictCopy() == copied else { return nil }
      case .text(let held):
        do {
          guard try NotesCrypto.text(of: copied, under: key).isSameText(as: held) else {
            return nil
          }
        } catch NotesCrypto.Error.authenticationFailed {
          return nil
        }
      }
      return .locked(try NotesCrypto.sealLockedNote(text, key: key).asConflictCopy())
    case (.plain, .locked), (.openLocked, .text):
      return nil
    }
  }

  /// What a note that holds `row` by now is to hold instead.
  func sealed(over row: Content?) throws -> (content: Content, key: LockedNoteKey?) {
    guard case .openLocked(let text, let key, let open) = self else { return (.text(text), nil) }
    let current = open.flatMap { row == .locked($0.blob) ? $0.key : nil } ?? key
    return (.locked(try NotesCrypto.sealLockedNote(text, key: current)), current)
  }
}

public enum EditAnswer: Equatable, Sendable {
  /// The note holds the typed text, sealed under the key where it was typed into an open locked note, and the new note
  /// named, if any, what its row held.
  case written(Note, under: LockedNoteKey?, replacedIn: String?)
  /// The note is locked and stays as it is, `beside` the note of its own that holds the typed text, sealed where it was typed
  /// into an open locked note.
  case keptInCopy(id: String, beside: Note)
  /// The note was gone or deleted and is there again, with the typed text.
  case broughtBack(Note, under: LockedNoteKey?)
  /// Nothing holds the typed text.
  case notWritten(Reason)

  public enum Reason: Equatable, Sendable {
    case locked
    case deleted
    case gone
  }
}

public enum DeleteAnswer: Equatable, Sendable {
  case deleted(DeletedNote)
  /// The note holds another content than the one that was shown, and stays as it is here.
  case changed(Note)
  /// No living note has the id.
  case notThere
}

public enum UndoAnswer: Equatable, Sendable {
  case broughtBack
  /// The note was there with another content, and a new note holds what the delete took.
  case keptInCopy(id: String)
  /// The note was there with the very content that the delete took.
  case isThereAlready
}

public enum PlainNoteSeal: Equatable, Sendable, NotShown {
  /// The row that the seal left: the note's, or, where another device had locked the note, whose row is `beside`, the row of
  /// the copy that holds what was typed into it here; `text` is what it sealed.
  case sealed(Note, text: String, beside: Note?)
  /// The note is locked already, with its row as it was found, or gone or deleted, with none.
  case nothingToSeal(locked: Note?)

  public var isSealed: Bool {
    if case .sealed = self { true } else { false }
  }
}

public struct BlobChange: Equatable, Sendable {
  let id: String
  let expected: LockedNote
  let blob: LockedNote

  public init(id: String, expected: LockedNote, blob: LockedNote) {
    self.id = id
    self.expected = expected
    self.blob = blob
  }
}
