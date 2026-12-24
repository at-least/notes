public import Foundation
import NotesCrypto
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

enum LocalStoreError: Error, CustomStringConvertible, LocalizedError {
  /// A file stamped by a build later than this one.
  case newerFile(version: Int)

  var description: String {
    switch self {
    case .newerFile(let version): "store file version \(version) is newer than this build reads"
    }
  }

  var errorDescription: String? { description }
}

private let noteColumns: SQL = "id, text, blob, edited_at, base_version, deleted, dirty, revision"

private let resumeKey = "resume"
private let epochKey = "epoch"
private let resyncKey = "resync"
/// The last revision an app write took: kept apart from the rows, so a removed row's revision is never taken again.
private let revisionKey = "revision"
/// Set once the file was vacuumed.
private let vacuumedKey = "vacuumed"

private let notesOpening: SQL = "CREATE TABLE notes"
private let noteColumnsDDL: SQL = """
   (
    id           TEXT PRIMARY KEY,
    text         TEXT,
    blob         BLOB,
    edited_at    INTEGER NOT NULL,
    base_version INTEGER NOT NULL,
    deleted      INTEGER NOT NULL,
    dirty        INTEGER NOT NULL,
    revision     INTEGER NOT NULL,
    CHECK (
      (deleted = 1 AND text IS NULL AND blob IS NULL)
      OR (deleted = 0 AND (text IS NULL) != (blob IS NULL))
    )
  )
  """
private let syncStateTable: SQL =
  "CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL)"
private let resyncSeenTable: SQL = "CREATE TABLE resync_seen (id TEXT PRIMARY KEY)"
private let listIndex: SQL = "CREATE INDEX notes_list ON notes(deleted, edited_at DESC)"
private let pushIndex: SQL = "CREATE INDEX notes_push ON notes(dirty, edited_at)"
private let restoreOver: SQL = """
  ON CONFLICT(id) DO UPDATE SET
    text = excluded.text, blob = excluded.blob, deleted = 0, dirty = 1,
    base_version = excluded.base_version, edited_at = excluded.edited_at, revision = excluded.revision
  """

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
      blob = "\(value)"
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
  fileprivate static let fileVersion = 1

  private let database: SQLiteDatabase

  private init(database: SQLiteDatabase) {
    self.database = database
  }

  /// Opens the store file at `path`, creating it when missing; a file with notes and no version stamp is rebuilt into
  /// this build's table, its notes kept. What a program that ended too soon left in the files is cleared
  /// (`clearRemovedTexts`).
  public static func open(path: URL) async throws -> LocalStore {
    let database = try SQLiteDatabase(path: path.path, file: .madeIfMissing)
    do {
      try await prepare(database)
    } catch {
      // Closed before the caller hears of it: the caller may open, move or remove the file at once.
      await database.close()
      throw error
    }
    let store = LocalStore(database: database)
    await store.clearRemovedTexts()
    return store
  }

  /// Makes the schema in a new file and rebuilds an older one's table; a later build's file is refused.
  private static func prepare(_ database: SQLiteDatabase) async throws {
    let version: Int = try await database.read { tx in try tx.value("PRAGMA user_version") } ?? 0
    switch version {
    case LocalStore.fileVersion:
      break
    case 0:
      try await database.write { tx in
        let exists: Bool =
          try tx.value(
            "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'notes')"
          ) ?? false
        if exists {
          try rebuild(tx)
        } else {
          try makeSchema(tx)
        }
        try tx.execute("PRAGMA user_version = \(literal: LocalStore.fileVersion)")
      }
    case let newer:
      throw LocalStoreError.newerFile(version: newer)
    }
  }

  /// Takes every text that a write awaited before this call replaced or removed out of the store's files; writes wait
  /// meanwhile. A failure is logged and not thrown: those writes stand, and the next call takes out what this one left.
  public func clearRemovedTexts() async {
    do {
      let isVacuumed =
        try await database.read { tx in
          try tx.value("SELECT EXISTS (SELECT 1 FROM sync_state WHERE key = \(vacuumedKey))")
        } ?? false
      if !isVacuumed {
        // The system's SQLite wrote the stores of the builds before 2026-12-13, and leaves a long text it removed in
        // the file's free pages. Which SQLite wrote a file, the file does not say.
        try await database.vacuum()
        try await database.write { tx in try setSyncValue(vacuumedKey, to: "1", in: tx) }
      }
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
        "SELECT \(sql: noteColumns) FROM notes WHERE deleted = 0 ORDER BY edited_at DESC, id"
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
        tx, id: id, body: .living(.text(text)), editedAt: now, base: 0, waiting: true,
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
        // On version 0: its push meets the deleted row on the server and moves the note onto that one's version
        try insert(
          tx, id: id, body: .living(.text(text)), editedAt: now, base: 0, waiting: true,
          revision: nextRevision(tx))
        return .broughtBack
      }
      switch note.body {
      case .deleted:
        guard case .keepsTheEdit(_, bringsBack: true) = lost, !text.isEmpty else {
          return .notWritten(.deleted)
        }
        // On the version the tombstone stands on, as a restore: a push of the delete under way finds another revision
        let revision = try nextRevision(tx)
        try tx.execute(
          """
          UPDATE notes SET text = \(text), deleted = 0, dirty = 1, revision = \(revision), edited_at = \(now)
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
          UPDATE notes SET text = \(text), dirty = 1, revision = \(revision), edited_at = \(now)
            WHERE id = \(id)
          """)
        guard held != typedOver, held != text else { return .written(replacedTextIn: nil) }
        let copyID = UUID().uuidString.lowercased()
        let copied = SyncDecisions.conflictCopyText(
          localTitle: Note.title(of: text), editedAt: note.updatedAt, copied: held,
          timeZone: timeZone)
        try insert(
          tx, id: copyID, body: .living(.text(copied)), editedAt: note.updatedAt, base: 0,
          waiting: true,
          revision: nextRevision(tx))
        return .written(replacedTextIn: copyID)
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
  public func sealPlainNote(id: String, now: Int, seal: @Sendable (String) throws -> Data)
    async throws -> PlainNoteSeal
  {
    try await database.write { tx in
      let row = try readNote(id, in: tx)?.note
      guard case .text(let text) = row?.content else { return .notPlain(locked: row) }
      let blob = try seal(text)
      requireLocked(blob, id: id)
      let revision = try nextRevision(tx)
      try tx.execute(
        """
        UPDATE notes SET text = NULL, blob = \(blob), dirty = 1, revision = \(revision), edited_at = \(now)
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

  /// The same, and answers the locked notes it left as they were too, read in the same transaction: a note is either among
  /// the ones rewrapped, among the others, or was not locked as the write ended.
  public func rewrapLockedBlobsAnsweringTheOthers(_ changes: [BlobChange]) async throws -> (
    rewrapped: [Note], others: [Note]
  ) {
    requireLocked(changes)
    return try await database.write { tx in
      let rewrapped = try writeBlobs(changes, editedAt: nil, in: tx)
      let ids = Set(rewrapped.map(\.id))
      let locked = try tx.rows("SELECT \(sql: noteColumns) FROM notes WHERE blob IS NOT NULL").map(
        readLiving)
      return (rewrapped, locked.filter { !ids.contains($0.id) })
    }
  }

  private func writeLockedBlobs(_ changes: [BlobChange], editedAt: Int?) async throws -> [Note] {
    requireLocked(changes)
    return try await database.write { tx in try writeBlobs(changes, editedAt: editedAt, in: tx) }
  }

  /// Deletes a living note and returns what `restore` brings back; nil when no living note has that id, and then
  /// nothing is written.
  public func deleteNote(id: String, now: Int) async throws -> DeletedNote? {
    try await database.write { tx in
      guard let note = try readNote(id, in: tx), case .living(let content) = note.body else {
        return nil
      }
      try delete(tx, note, now: now)
      return DeletedNote(id: id, content: content, updatedAt: note.updatedAt, base: note.base)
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

  public func restore(_ note: DeletedNote) async throws {
    try await database.write { tx in
      try insert(
        tx, id: note.id, body: .living(note.content), editedAt: note.updatedAt, base: note.base,
        waiting: true,
        revision: nextRevision(tx), onConflict: restoreOver)
    }
  }

  func waitingNoteIDs() async throws -> [String] {
    try await database.read { tx in
      try tx.values("SELECT id FROM notes WHERE dirty = 1 ORDER BY edited_at, id")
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

  /// The pull point the page wrote, and the number of notes it left waiting: rebased over a restored server's older
  /// row, or swept at a resync's end.
  @discardableResult
  func writePullPage(writes: [NoteWrite], resume: Int, epoch: String, walk: WalkPage?)
    async throws -> (point: PullPoint, leftWaiting: Int)
  {
    try await database.write { tx in
      var leftWaiting = 0
      for write in writes {
        if try apply(write, in: tx), write.leavesSomethingWaiting { leftWaiting += 1 }
      }
      if let walk {
        if walk.isFirst { try tx.execute("DELETE FROM resync_seen") }
        try recordSeen(walk.ids, in: tx)
        if walk.isLast { leftWaiting += try sweep(tx) }
      }
      let point = PullPoint(resume: resume, epoch: epoch, isWalking: walk?.isLast == false)
      try setSyncValue(resumeKey, to: String(resume), in: tx)
      try setSyncValue(epochKey, to: epoch, in: tx)
      try setSyncValue(resyncKey, to: point.isWalking ? "1" : "0", in: tx)
      return (point, leftWaiting)
    }
  }
}

// MARK: - Statements

private func readNote(_ row: SQLiteRow) throws -> StoredNote {
  let deleted: Int = try row["deleted"]
  let body: StoredNote.Body
  if deleted == 1 {
    body = .deleted
  } else if let blob: Data = try row["blob"] {
    body = .living(.locked(blob))
  } else {
    body = .living(.text(try row["text"]))
  }
  let dirty: Int = try row["dirty"]
  return StoredNote(
    id: try row["id"], body: body, updatedAt: try row["edited_at"], base: try row["base_version"],
    isWaiting: dirty == 1, revision: try row["revision"])
}

/// A row that a statement for living notes alone gave.
private func readLiving(_ row: SQLiteRow) throws -> Note {
  let stored = try readNote(row)
  guard let note = stored.note else {
    fatalError("the row of the deleted note \(stored.id) came back from a read of living notes")
  }
  return note
}

private func readNote(_ id: String, in tx: SQLiteReadTx) throws -> StoredNote? {
  try tx.row("SELECT \(sql: noteColumns) FROM notes WHERE id = \(id)").map(readNote)
}

private func makeSchema(_ tx: SQLiteWriteTx) throws {
  try tx.execute("\(sql: notesOpening) \(sql: noteColumnsDDL)")
  try tx.execute(syncStateTable)
  try tx.execute(resyncSeenTable)
  try tx.execute(listIndex)
  try tx.execute(pushIndex)
}

/// A file with notes and no stamp: its rows move into this build's table under the names they had.
private func rebuild(_ tx: SQLiteWriteTx) throws {
  // `blob` exists only in a file a build that knew locking had opened.
  let columns: [String] = try tx.rows("PRAGMA table_info(\(identifier: "notes"))").map {
    try $0["name"]
  }
  let blobColumn: SQL = columns.contains("blob") ? "blob" : "NULL"
  try tx.execute("\(sql: notesOpening)_new \(sql: noteColumnsDDL)")
  try tx.execute(
    "CREATE TABLE IF NOT EXISTS sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
  try tx.execute("CREATE TABLE IF NOT EXISTS resync_seen (id TEXT PRIMARY KEY)")
  try tx.execute("UPDATE sync_state SET key = 'resume' WHERE key = 'cursor'")
  try tx.execute(
    """
    INSERT INTO notes_new (id, text, blob, edited_at, base_version, deleted, dirty, revision)
      SELECT id,
             CASE WHEN deleted = 1 THEN NULL ELSE text END,
             CASE WHEN deleted = 1 THEN NULL ELSE \(sql: blobColumn) END,
             updated_at,
             base_version,
             deleted,
             deleted = 1 OR local_rev > synced_rev,
             rowid
      FROM notes
    """)
  try tx.execute("DROP TABLE notes")
  try tx.execute("ALTER TABLE notes_new RENAME TO notes")
  try tx.execute(listIndex)
  try tx.execute(pushIndex)
}

private func delete(_ tx: SQLiteWriteTx, _ note: StoredNote, now: Int) throws {
  if note.base == 0 {
    try tx.execute("DELETE FROM notes WHERE id = \(note.id)")
  } else {
    let revision = try nextRevision(tx)
    try tx.execute(
      """
      UPDATE notes SET deleted = 1, text = NULL, blob = NULL, dirty = 1, revision = \(revision),
        edited_at = \(now) WHERE id = \(note.id)
      """)
  }
}

/// The revision the next app write takes: one past every revision taken before, removed rows' included.
private func nextRevision(_ tx: SQLiteWriteTx) throws -> Int {
  let next: Int =
    try tx.value(
      """
      SELECT 1 + COALESCE(
        (SELECT CAST(value AS INTEGER) FROM sync_state WHERE key = \(revisionKey)),
        (SELECT MAX(revision) FROM notes),
        0)
      """) ?? 0
  try setSyncValue(revisionKey, to: String(next), in: tx)
  return next
}

/// Every new note is written here (a restore brings back an id this wrote), so a note's id is lowercase.
private func insert(
  _ tx: SQLiteWriteTx, id: String, body: StoredNote.Body, editedAt: Int, base: Int, waiting: Bool,
  revision: Int,
  onConflict: SQL = ""
) throws {
  guard id == id.lowercased() else { throw NoteIDNotLowercase(id: id) }
  let columns = body.columns
  try tx.execute(
    """
    INSERT INTO notes (id, text, blob, deleted, edited_at, base_version, dirty, revision)
      VALUES (\(id), \(sql: columns.text), \(sql: columns.blob), \(sql: columns.deleted), \(editedAt), \(base),
              \(waiting), \(revision))
    \(sql: onConflict)
    """)
}

/// Applies one sync write; false when an app write made meanwhile kept it from landing.
private func apply(_ write: NoteWrite, in tx: SQLiteWriteTx) throws -> Bool {
  let read: StoredNote
  let edit: Edit
  let copy: ConflictCopy?
  switch write {
  case .insert(let id, let content, let base, let editedAt):
    try insert(
      tx, id: id, body: .living(content), editedAt: editedAt, base: base, waiting: false,
      revision: StoredNote.syncInsertRevision)
    return true
  case .change(let readBefore, let decided, let copyToInsert):
    (read, edit, copy) = (readBefore, decided, copyToInsert)
  }
  func guarded(_ setting: SQL) throws -> Bool {
    try tx.execute("\(sql: setting) WHERE id = \(read.id) AND revision = \(read.revision)") == 1
  }
  let landed: Bool
  switch edit {
  case .stand(let base):
    landed = try guarded("UPDATE notes SET base_version = \(base), dirty = 0")
    if !landed,
      let after = SyncDecisions.acceptedOverAppWrite(
        sent: read, current: try readNote(read.id, in: tx), version: base)
    {
      try keepWaiting(after, id: read.id, in: tx)
    }
  case .rebase(let base):
    landed = try guarded("UPDATE notes SET base_version = \(base), dirty = 1")
  case .take(let content, let base, let editedAt):
    let columns = StoredNote.Body.living(content).columns
    landed = try guarded(
      """
      UPDATE notes SET text = \(sql: columns.text), blob = \(sql: columns.blob), deleted = \(sql: columns.deleted),
        edited_at = \(editedAt), base_version = \(base), dirty = 0
      """)
  case .remove:
    landed = try guarded("DELETE FROM notes")
  }
  guard landed else { return false }
  if let copy {
    try insert(
      tx, id: copy.id, body: .living(.text(copy.text)), editedAt: copy.editedAt, base: 0,
      waiting: true,
      revision: StoredNote.syncInsertRevision)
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
      UPDATE notes SET text = \(copied), dirty = 1, revision = \(revision)
        WHERE id = \(copy.id) AND text = \(copy.text)
      """) == 1
  {
    return TypedCopy(id: copy.id, text: copied, lockedAt: editedAt)
  }
  let id = UUID().uuidString.lowercased()
  try insert(
    tx, id: id, body: .living(.text(copied)), editedAt: editedAt, base: 0, waiting: true,
    revision: revision)
  return TypedCopy(id: id, text: copied, lockedAt: editedAt)
}

private func keepWaiting(_ write: AcceptedOverAppWrite, id: String, in tx: SQLiteWriteTx) throws {
  switch write {
  case .moveOnto(let base):
    try tx.execute("UPDATE notes SET base_version = \(base) WHERE id = \(id)")
  case .deleteWaiting(let base, let editedAt):
    try insert(
      tx, id: id, body: .deleted, editedAt: editedAt, base: base, waiting: true,
      revision: StoredNote.syncInsertRevision)
  }
}

private func recordSeen(_ ids: [String], in tx: SQLiteWriteTx) throws {
  for id in ids {
    try tx.execute("INSERT OR REPLACE INTO resync_seen (id) VALUES (\(id))")
  }
}

private func sweep(_ tx: SQLiteWriteTx) throws -> Int {
  let swept = try tx.execute(
    """
    UPDATE notes SET dirty = 1, base_version = 0
    WHERE deleted = 0 AND base_version > 0 AND dirty = 0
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

/// Writes each change whose row still holds its expected blob, and answers those rows as they are then.
private func writeBlobs(_ changes: [BlobChange], editedAt: Int?, in tx: SQLiteWriteTx) throws
  -> [Note]
{
  var written: [Note] = []
  for change in changes {
    let revision = try nextRevision(tx)
    let changed = try tx.execute(
      """
      UPDATE notes SET blob = \(change.blob), dirty = 1, revision = \(revision),
        edited_at = COALESCE(\(editedAt), edited_at)
        WHERE id = \(change.id) AND blob = \(change.expected)
      """)
    if changed == 1, let row = try readNote(change.id, in: tx)?.note {
      written.append(row)
    }
  }
  return written
}

private func requireLocked(_ changes: [BlobChange]) {
  for change in changes {
    requireLocked(change.blob, id: change.id)
  }
}

/// A blob that is not a locked note's would be stored as one and sent as one: the process stops first.
private func requireLocked(_ blob: Data, id: String) {
  guard NotesCrypto.isLockedNote(blob) else {
    fatalError("a locked-blob write on \(id) with a blob without the 0x02 format byte")
  }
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
  let expected: Data
  let blob: Data

  public init(id: String, expected: Data, blob: Data) {
    self.id = id
    self.expected = expected
    self.blob = blob
  }
}
