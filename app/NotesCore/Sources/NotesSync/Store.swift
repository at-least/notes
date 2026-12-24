public import Foundation
import NotesAPI
public import NotesCrypto
import OneSQLite
import os

private let storeLog = Logger(subsystem: "com.newlix.notesapp", category: "store")

/// A note id with a capital: the server takes lowercase ids alone, and the id in a blob's authenticated data must be
/// the one on the wire.
public struct NoteIDNotLowercase: Error, Equatable {
  public let id: String

  public init(id: String) {
    self.id = id
  }
}

enum LocalStoreError: Error, Equatable, CustomStringConvertible, LocalizedError {
  /// A file that is not of this build's form, by its number (`PRAGMA user_version`): an earlier app's or a later build's.
  case otherForm(path: String, version: Int)
  case noRevisionCounter

  var description: String {
    switch self {
    case .otherForm(let path, let version):
      "the store file \(path) is of form \(version), and this build reads form \(LocalStore.fileVersion) alone: open it with the build that made it, or move it, and the files beside it named as it is with -wal and -shm after, to another folder, and the app makes a new one"
    case .noRevisionCounter:
      "sync_state holds no \"\(revisionKey)\", which is written as the store file is made"
    }
  }

  var errorDescription: String? { description }
}

private let noteColumns: SQL = "id, text, blob, edited_at, base, deleted, waiting, sent, revision"

/// What a `Note` holds: the list is read again and again, and decodes no column of the sync's.
private let livingColumns: SQL = "id, text, blob, edited_at, waiting"

private let resumeKey = "resume"
private let epochKey = "epoch"
private let resyncKey = "resync"
/// How many puts of one note that got no answer are remembered, the newest. A save forgotten that way is met as another
/// device's text would be: it costs a conflict copy and no text.
let sentKept = 100
/// The last revision an app write took: kept apart from the rows, so a removed row's revision is never taken again.
private let revisionKey = "revision"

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
    revision  INTEGER NOT NULL,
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

  private let database: SQLiteDatabase

  private init(database: SQLiteDatabase) {
    self.database = database
  }

  /// Opens the store file at `path`, creating it when missing. What a program that ended too soon left in the files is
  /// cleared (`clearRemovedTexts`).
  public static func open(path: URL) async throws -> LocalStore {
    let database = try SQLiteDatabase(path: path.path, file: .madeIfMissing)
    do {
      try await prepare(database, at: path)
    } catch {
      // Closed before the caller hears of it: the caller may open, move or remove the file at once.
      await database.close()
      throw error
    }
    let store = LocalStore(database: database)
    await store.clearRemovedTexts()
    return store
  }

  /// Makes the schema in a file that holds nothing; one of another form is refused before anything is written to it.
  private static func prepare(_ database: SQLiteDatabase, at path: URL) async throws {
    let (version, holdsNothing): (Int, Bool) = try await database.read { tx in
      (
        try tx.value("PRAGMA user_version") ?? 0,
        try tx.value("SELECT NOT EXISTS (SELECT 1 FROM sqlite_master)") ?? false
      )
    }
    if version == fileVersion { return }
    guard version == 0, holdsNothing else {
      throw LocalStoreError.otherForm(path: path.path, version: version)
    }
    try await database.write { tx in
      for statement in schema { try tx.execute(statement) }
      try setSyncValue(revisionKey, to: "0", in: tx)
      try tx.execute("PRAGMA user_version = \(literal: fileVersion)")
    }
  }

  /// Takes every text that a write awaited before this call replaced or removed out of the store's files; writes wait
  /// meanwhile. A failure is logged and not thrown: those writes stand, and the next call takes out what this one left.
  public func clearRemovedTexts() async {
    do {
      try await database.emptyWriteAheadLog()
    } catch {
      storeLog.error(
        "the text of a note locked or deleted may still be read in the store's files, until the next lock, sync or launch clears them: \(String(describing: error), privacy: .public)"
      )
    }
  }

  /// Returns once the file is no longer open here; a call made after it throws `SQLiteError.closed`. A store never
  /// closed closes some time after its last reference goes.
  public func close() async {
    await database.close()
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
        sent: [],
        revision: nextRevision(tx))
    }
  }

  /// Writes the text an edit left into its note, and says what else that took: a note of its own for the text the row
  /// held, or for the typed one, where the two do not go into one row.
  ///
  /// `typedOver` is what the store last held of the note as the editor knew it. A living plain row that holds another
  /// text (a pull's, which the editor did not show yet) keeps both, as two edits that meet at a push do: the note takes
  /// `text`, on the version the row stands on, and a new note holds the row's text, its first line dated in `timeZone`.
  /// `lost` says what becomes of the edit where no living plain row has that id.
  public func writeEdit(
    id: String, text: String, typedOver: String, ifRowIsLost lost: LostRow, now: Int,
    timeZone: TimeZone
  ) async throws -> EditAnswer {
    let answer = try await database.write { tx -> EditAnswer in
      guard let note = try readNote(id, in: tx) else {
        guard case .keepsTheEdit(_, bringsBack: true) = lost, !text.isEmpty else {
          return .notWritten(.gone)
        }
        // On no version: its push meets the deleted row on the server and moves the note onto that one's version
        try insert(
          tx, id: id, body: .living(.text(text)), editedAt: now, base: .none, waiting: .edited,
          sent: [],
          revision: nextRevision(tx))
        return .broughtBack
      }
      switch note.body {
      case .deleted:
        guard case .keepsTheEdit(_, bringsBack: true) = lost, !text.isEmpty else {
          return .notWritten(.deleted)
        }
        // On what the delete stands on, as a restore: a push of the delete under way finds another revision
        let revision = try nextRevision(tx)
        try tx.execute(
          """
          UPDATE notes SET text = \(text), deleted = 0, waiting = 'edited', revision = \(revision), edited_at = \(now)
            WHERE id = \(id)
          """)
        return .broughtBack
      case .living(.locked):
        guard case .keepsTheEdit(let copy, _) = lost, !text.isEmpty else {
          return .notWritten(.locked)
        }
        return .keptInCopy(
          try writeTypedCopy(
            tx, of: text, after: copy, lockedAt: note.updatedAt, timeZone: timeZone))
      case .living(.text(let held)):
        let revision = try nextRevision(tx)
        try tx.execute(
          """
          UPDATE notes SET text = \(text), waiting = 'edited', revision = \(revision), edited_at = \(now)
            WHERE id = \(id)
          """)
        guard held != typedOver, held != text else { return .written(replacedTextIn: nil) }
        return .written(
          replacedTextIn: try insertConflictCopy(
            tx, of: .text(held), metIn: .text(text), editedAt: note.updatedAt, timeZone: timeZone))
      }
    }
    switch answer {
    case .written(replacedTextIn: let copyID?):
      storeLog.log(
        "note \(id, privacy: .public) was typed over a text its row no longer held: conflict copy \(copyID, privacy: .public) written"
      )
    case .keptInCopy(let copy):
      storeLog.log(
        "note \(id, privacy: .public) was locked elsewhere before what was typed into it was written: conflict copy \(copy.id, privacy: .public) holds the typed text"
      )
    case .broughtBack:
      storeLog.log(
        "note \(id, privacy: .public) was deleted elsewhere, or discarded here as empty, before what was typed into it was written: the note is back with the typed text"
      )
    case .written(replacedTextIn: nil), .notWritten:
      break
    }
    return answer
  }

  /// Seals a live plain note's text into a locked blob. The text can be read in the store's files until
  /// `clearRemovedTexts`.
  ///
  /// The `seal` runs inside the write, with the writer held until it returns: it must not touch the store.
  public func sealPlainNote(id: String, now: Int, seal: @Sendable (String) throws -> LockedNote)
    async throws -> PlainNoteSeal
  {
    try await database.write { tx in
      let row = try readNote(id, in: tx)?.note
      guard case .text(let text) = row?.content else { return .notPlain(locked: row) }
      let blob = try seal(text)
      let revision = try nextRevision(tx)
      try tx.execute(
        """
        UPDATE notes SET text = NULL, blob = \(blob.bytes), waiting = 'edited', revision = \(revision), edited_at = \(now)
          WHERE id = \(id)
        """)
      guard let sealed = try readNote(id, in: tx)?.note else {
        fatalError("the row of note \(id) is gone in the write that sealed it")
      }
      return .sealed(sealed)
    }
  }

  /// Writes each change whose row still holds its expected blob, and answers those rows as they are then.
  public func replaceLockedBlobs(_ changes: [BlobChange], now: Int) async throws -> [Note] {
    try await writeLockedBlobs(changes, editedAt: now)
  }

  /// The same for a re-wrap under another password, which edits nothing: each row keeps its edit date and its place in the
  /// list.
  public func rewrapLockedBlobs(_ changes: [BlobChange]) async throws -> [Note] {
    try await writeLockedBlobs(changes, editedAt: nil)
  }

  /// The same, and answers the ids of the locked notes it left as they were too, read in the same transaction: a note is
  /// either among the ones rewrapped, among the others, or was not locked as the write ended.
  public func rewrapLockedBlobsAnsweringTheOthers(_ changes: [BlobChange]) async throws -> (
    rewrapped: [Note], others: [String]
  ) {
    try await database.write { tx in
      let rewrapped = try writeBlobs(changes, editedAt: nil, in: tx)
      let ids = Set(rewrapped.map(\.id))
      return (rewrapped, try readLockedIDs(tx).filter { !ids.contains($0) })
    }
  }

  public func lockedNoteIDs() async throws -> [String] {
    try await database.read { tx in try readLockedIDs(tx) }
  }

  private func writeLockedBlobs(_ changes: [BlobChange], editedAt: Int?) async throws -> [Note] {
    try await database.write { tx in try writeBlobs(changes, editedAt: editedAt, in: tx) }
  }

  /// Deletes a living note and returns what `restore` brings back; nil when no living note has that id, and then
  /// nothing is written.
  public func deleteNote(id: String, now: Int) async throws -> DeletedNote? {
    try await database.write { tx in
      guard let note = try readNote(id, in: tx), case .living(let content) = note.body else {
        return nil
      }
      try delete(tx, note, now: now)
      return DeletedNote(
        id: id, content: content, updatedAt: note.updatedAt, base: note.base, sent: note.sent)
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
        if living.content == deleted.content { return .isThereAlready }
        return .keptInCopy(
          id: try insertConflictCopy(
            tx, of: deleted.content, metIn: living.content, editedAt: deleted.updatedAt,
            timeZone: timeZone))
      }
      try tx.execute("DELETE FROM notes WHERE id = \(deleted.id)")
      try insert(
        tx, id: deleted.id, body: .living(deleted.content), editedAt: deleted.updatedAt,
        base: deleted.base, waiting: .edited, sent: deleted.sent, revision: nextRevision(tx))
      return .broughtBack
    }
    if case .keptInCopy(let copyID) = answer {
      storeLog.log(
        "note \(deleted.id, privacy: .public) was there again before its delete was undone: conflict copy \(copyID, privacy: .public) holds what the delete took"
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

  /// Writes the hash of a blob about to be put into the note's `sent`; nil, with nothing written, where the note no longer
  /// holds the revision it was read with.
  func rememberSending(_ hash: SentHash, of note: StoredNote) async throws -> StoredNote? {
    try await database.write { tx in
      guard let row = try readNote(note.id, in: tx), row.revision == note.revision else {
        return nil
      }
      try setSent(Array((row.sent + [hash]).suffix(sentKept)), of: note.id, in: tx)
      return try readNote(note.id, in: tx)
    }
  }

  /// Takes out the hash of a blob the server refused, whatever the app wrote since.
  func forgetSending(_ hash: SentHash, of id: String) async throws {
    try await database.write { tx in
      guard let row = try readNote(id, in: tx) else { return }
      try setSent(row.sent.filter { $0 != hash }, of: id, in: tx)
    }
  }

  /// Nil before the first page landed.
  func pullPoint() async throws -> PullPoint? {
    try await database.read { tx in
      var state: [String: String] = [:]
      for row in try tx.rows("SELECT key, value FROM sync_state") {
        let key: String = try row["key"]
        state[key] = try row["value"]
      }
      guard let resume = state[resumeKey].flatMap({ Int($0) }), let epoch = state[epochKey] else {
        return nil
      }
      return PullPoint(resume: resume, epoch: epoch, isWalking: state[resyncKey] == "1")
    }
  }

  func storedNotes(ids: [String]) async throws -> [String: StoredNote] {
    guard !ids.isEmpty else { return [:] }
    return try await database.read { tx in
      let found = try tx.rows("SELECT \(sql: noteColumns) FROM notes WHERE id IN (\(ids))").map(
        readNote)
      return Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0) })
    }
  }

  /// Whether the write landed, its copy with it: an app write made meanwhile leaves both unwritten.
  func writePushAnswer(_ write: NoteWrite) async throws -> Bool {
    try await database.write { tx in try apply(write, in: tx) }
  }

  /// The pull point the page wrote, its writes that landed, and the number of notes swept as lost at a walk's end.
  @discardableResult
  func writePullPage(writes: [NoteWrite], resume: Int, epoch: String, walk: WalkPage?)
    async throws -> (point: PullPoint, landed: [NoteWrite], swept: Int)
  {
    try await database.write { tx in
      let landed = try writes.filter { try apply($0, in: tx) }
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
      return (point, landed, swept)
    }
  }
}

// MARK: - Statements

private func readNote(_ row: SQLiteRow) throws -> StoredNote {
  let deleted: Int = try row["deleted"]
  let sent: String = try row["sent"]
  return StoredNote(
    id: try row["id"], body: deleted == 1 ? .deleted : .living(try readContent(row)),
    updatedAt: try row["edited_at"],
    base: try SavedVersions(json: try row["base"]), waiting: try readWaiting(row),
    sent: try JSONDecoder().decode([SentHash].self, from: Data(sent.utf8)),
    revision: try row["revision"])
}

/// Of a living note's row.
private func readContent(_ row: SQLiteRow) throws -> Content {
  if let blob: Data = try row["blob"] { return .locked(try LockedNote(bytes: blob)) }
  return .text(try row["text"])
}

private func readWaiting(_ row: SQLiteRow) throws -> Waiting {
  let name: String = try row["waiting"]
  guard let waiting = Waiting(rawValue: name) else {
    fatalError("the table's CHECK let \"\(name)\" into the column waiting")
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
      UPDATE notes SET deleted = 1, text = NULL, blob = NULL, waiting = 'edited', revision = \(revision),
        edited_at = \(now) WHERE id = \(note.id)
      """)
  }
}

/// The revision the next app write takes: one past every revision taken before, removed rows' included.
private func nextRevision(_ tx: SQLiteWriteTx) throws -> Int {
  let last: Int? = try tx.value(
    "SELECT CAST(value AS INTEGER) FROM sync_state WHERE key = \(revisionKey)")
  guard let last else { throw LocalStoreError.noRevisionCounter }
  try setSyncValue(revisionKey, to: String(last + 1), in: tx)
  return last + 1
}

private func setSent(_ hashes: [SentHash], of id: String, in tx: SQLiteWriteTx) throws {
  let list = String(decoding: try JSONEncoder().encode(hashes), as: UTF8.self)
  try tx.execute("UPDATE notes SET sent = \(list) WHERE id = \(id)")
}

/// Every new note is written here (a restore brings back an id this wrote), so a note's id is lowercase.
@discardableResult
private func insert(
  _ tx: SQLiteWriteTx, id: String, body: StoredNote.Body, editedAt: Int, base: SavedVersions,
  waiting: Waiting, sent: [SentHash], revision: Int, onConflict: SQL = ""
) throws -> Bool {
  guard id == id.lowercased() else { throw NoteIDNotLowercase(id: id) }
  let columns = body.columns
  let sentList = String(decoding: try JSONEncoder().encode(sent), as: UTF8.self)
  return try tx.execute(
    """
    INSERT INTO notes (id, text, blob, deleted, edited_at, base, waiting, sent, revision)
      VALUES (\(id), \(sql: columns.text), \(sql: columns.blob), \(sql: columns.deleted), \(editedAt),
              \(base.json), \(waiting.rawValue), \(sentList), \(revision))
    \(sql: onConflict)
    """) == 1
}

/// Applies one sync write; false when an app write made meanwhile kept it from landing.
private func apply(_ write: NoteWrite, in tx: SQLiteWriteTx) throws -> Bool {
  let read: StoredNote
  let edit: Edit
  let copy: ConflictCopy?
  switch write {
  case .insert(let id, let content, let base, let editedAt):
    return try insert(
      tx, id: id, body: .living(content), editedAt: editedAt, base: base, waiting: .no, sent: [],
      revision: StoredNote.syncInsertRevision, onConflict: "ON CONFLICT(id) DO NOTHING")
  case .change(let readBefore, let decided, let copyToInsert):
    (read, edit, copy) = (readBefore, decided, copyToInsert)
  }
  /// Every write that lands answers the note's puts, so it empties `sent`.
  func set(_ setting: SQL) throws -> Bool {
    try tx.execute(
      "UPDATE notes SET \(sql: setting), sent = '[]' WHERE id = \(read.id) AND revision = \(read.revision)"
    ) == 1
  }
  /// The base alone, wherever the app wrote since the read, on a row that still stands on the base that was put.
  func moveBase(onto versions: SavedVersions) throws -> Bool {
    try tx.execute(
      "UPDATE notes SET base = \(versions.json), sent = '[]' WHERE id = \(read.id) AND base = \(read.base.json)"
    ) == 1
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
    landed = try set(
      """
      text = \(sql: columns.text), blob = \(sql: columns.blob), deleted = \(sql: columns.deleted),
        edited_at = \(editedAt), base = \(versions.json), waiting = 'no'
      """)
  case .remove:
    landed = try remove()
  }
  guard landed else { return false }
  if let copy {
    try insert(
      tx, id: copy.id, body: .living(copy.content), editedAt: copy.editedAt, base: .none,
      waiting: .edited, sent: [], revision: StoredNote.syncInsertRevision)
  }
  return true
}

/// The note that holds `text`, typed into a note whose row was locked at `lockedAt`: `copy` where an earlier edit of
/// the same typing left it so and nobody wrote it since, or a new one.
private func writeTypedCopy(
  _ tx: SQLiteWriteTx, of text: String, after copy: TypedCopy?, lockedAt: Int, timeZone: TimeZone
) throws -> TypedCopy {
  let editedAt = copy?.lockedAt ?? lockedAt
  let copied = SyncDecisions.conflictCopyText(
    localTitle: Note.title(of: text), editedAt: editedAt, copied: text, timeZone: timeZone)
  let revision = try nextRevision(tx)
  if let copy,
    try tx.execute(
      """
      UPDATE notes SET text = \(copied), waiting = 'edited', revision = \(revision)
        WHERE id = \(copy.id) AND text = \(copy.text)
      """) == 1
  {
    return TypedCopy(id: copy.id, text: copied, lockedAt: editedAt)
  }
  let id = UUID().uuidString.lowercased()
  try insert(
    tx, id: id, body: .living(.text(copied)), editedAt: editedAt, base: .none, waiting: .edited,
    sent: [],
    revision: revision)
  return TypedCopy(id: id, text: copied, lockedAt: editedAt)
}

/// A new note, to go up, for a content that another one keeps out of its note; answers its id.
private func insertConflictCopy(
  _ tx: SQLiteWriteTx, of copied: Content, metIn note: Content, editedAt: Int, timeZone: TimeZone
) throws -> String {
  let id = UUID().uuidString.lowercased()
  let content = SyncDecisions.conflictCopy(
    of: copied, metIn: note, editedAt: editedAt, timeZone: timeZone)
  try insert(
    tx, id: id, body: .living(content), editedAt: editedAt, base: .none, waiting: .edited, sent: [],
    revision: nextRevision(tx))
  return id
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

private func setSyncValue(_ key: String, to value: String, in tx: SQLiteWriteTx) throws {
  try tx.execute(
    "INSERT INTO sync_state (key, value) VALUES (\(key), \(value)) ON CONFLICT(key) DO UPDATE SET value = excluded.value"
  )
}

/// Writes each change whose row still holds its expected blob, and answers those rows as they are then. With no
/// `editedAt` it is a re-wrap, which leaves an edit that waits an edit.
private func writeBlobs(_ changes: [BlobChange], editedAt: Int?, in tx: SQLiteWriteTx) throws
  -> [Note]
{
  var written: [Note] = []
  for change in changes {
    let revision = try nextRevision(tx)
    let waiting: SQL =
      editedAt == nil ? "CASE waiting WHEN 'edited' THEN 'edited' ELSE 'rewrapped' END" : "'edited'"
    let changed = try tx.execute(
      """
      UPDATE notes SET blob = \(change.blob.bytes), waiting = \(sql: waiting), revision = \(revision),
        edited_at = COALESCE(\(editedAt), edited_at)
        WHERE id = \(change.id) AND blob = \(change.expected.bytes)
      """)
    if changed == 1, let row = try readNote(change.id, in: tx)?.note {
      written.append(row)
    }
  }
  return written
}

/// What becomes of an edit whose note has no living plain row by the time it is written. One that left no text is written
/// nowhere: it brings no note back and makes no copy, and a copy made before keeps what it holds.
public enum LostRow: Equatable, Sendable {
  case dropsTheEdit
  /// As a push keeps an edit that meets another device's: a locked row stays as it is and a new note holds the typed
  /// text, `in` the one an earlier edit of the same typing was given. A row that is gone or deleted is there again with
  /// the text where `bringsBack`, which another device's delete and a discard of the empty note ask for, and the person's
  /// own delete does not.
  case keepsTheEdit(in: TypedCopy?, bringsBack: Bool)
}

/// The conflict copy that holds what was typed into a note another device locked.
public struct TypedCopy: Equatable, Sendable {
  public let id: String
  /// The whole text written, its first line included.
  let text: String
  let lockedAt: Int
}

public enum EditAnswer: Equatable, Sendable {
  /// The note holds the typed text, and the new note named, if any, the text its row held.
  case written(replacedTextIn: String?)
  /// The note is locked and stays as it is; a note of its own holds the typed text.
  case keptInCopy(TypedCopy)
  /// The note was gone or deleted and is there again, with the typed text.
  case broughtBack
  /// Nothing holds the typed text.
  case notWritten(Reason)

  public enum Reason: Equatable, Sendable {
    case locked
    case deleted
    case gone
  }
}

public enum UndoAnswer: Equatable, Sendable {
  case broughtBack
  /// The note was there with another content, and a new note holds what the delete took.
  case keptInCopy(id: String)
  /// The note was there with the very content that the delete took.
  case isThereAlready
}

public enum PlainNoteSeal: Equatable, Sendable {
  /// The note's row as the seal left it.
  case sealed(Note)
  /// Nothing was sealed: the note is locked already, with its row as it was found, or gone or deleted, with none.
  case notPlain(locked: Note?)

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
