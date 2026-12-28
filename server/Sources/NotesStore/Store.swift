public import Foundation
public import Logging
public import OneSQLite

/// What a note's put gives it and its row holds: a living note's blob, or that it is deleted.
public enum NoteContent: Equatable, Sendable {
  case living(Data)
  case deleted
}

/// A note as the server answers it. On the wire it is `id`, `versions`, `deleted`, `blob` and `updated_at`.
public struct NoteRow: Encodable, Equatable, Sendable {
  public var id: String
  public var versions: SavedVersions
  public var content: NoteContent
  public var updatedAt: Int64

  private enum CodingKeys: String, CodingKey {
    case id, versions, deleted, blob
    case updatedAt = "updated_at"
  }

  /// `blob` is on the wire even when there is none, as null: the app's decoder refuses a row without the key.
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(versions, forKey: .versions)
    switch content {
    case .living(let blob):
      try container.encode(false, forKey: .deleted)
      try container.encode(blob, forKey: .blob)
    case .deleted:
      try container.encode(true, forKey: .deleted)
      try container.encodeNil(forKey: .blob)
    }
    try container.encode(updatedAt, forKey: .updatedAt)
  }
}

/// One page of the notes changed after a `since`, oldest change first.
public struct ChangesPage: Sendable {
  public var notes: [NoteRow]
  /// The `since` of the page after this one: the seq of the last note, or the `since` asked for where none came.
  public var next: Int64
  /// Whether the page ended at a bound (`Store.mostRowsOfAPage`, `Store.mostBytesOfAPage`): the page after it may be empty.
  public var more: Bool
}

/// The keyring's one row.
public struct KeyringRow: Codable, Equatable, Sendable {
  public var version: Int64
  public var blob: Data

  public init(version: Int64, blob: Data) {
    self.version = version
    self.blob = blob
  }
}

/// What a guarded write did: it landed, at `written`, or nothing was written, as `current` stood against it.
public enum WriteResult<Written: Sendable, Current: Sendable>: Sendable {
  case written(Written)
  case conflict(current: Current)
}

public enum StoreError: Error, Equatable {
  /// A live note or a keyring cannot be written without its blob.
  case emptyBlob
  /// Only a living content that has versions can be put back under them.
  case nothingToPutBack
  /// The keyring answer that the sender of a put acted on is another start's: it may have been of another database.
  case otherEpoch
  /// The number of the note's last save, or the one its base has in this epoch, is the largest there is.
  case noNextNumber
  /// OneSQLite's `noFile` or `emptyFile` for the path a database was to be opened at. Its words name the steps that save the
  /// rows of a database that was there, and stand first; `madeBy`, here and below, is what they cannot name: the command that
  /// makes a new database at this very path. Every other refusal of OneSQLite's is thrown as it is, as this server has
  /// nothing to add to it.
  case noDatabase(SQLiteError, madeBy: String)
  /// A database is there with nothing in its schema and no stamp.
  case nothingInDatabase(path: String, madeBy: String)
  /// OneSQLite's `fileExists` for the path a new database was to be made at.
  case notNew(SQLiteError, path: String)
  /// The file's schema holds something and the file has no stamp (its `PRAGMA user_version` is 0): a database from before
  /// this server.
  case schemaWithoutStamp(path: String, madeBy: String)
  /// The file's `PRAGMA user_version` is another than this build's.
  case formNotRead(stamp: Int64, path: String)
  /// A write was rolled back, for a trouble that there was by its end, or was not begun, for one that was known as it was called.
  case notWritten(DatabaseTrouble)
  /// A read was not begun, as a call had met a damaged file.
  case notRead(DatabaseTrouble)
  /// What a look at a served database found.
  case notToBeEnded(DatabaseTrouble)
  /// A run over the database is over, and the database was not closed. `runEndedIn` is the error of the run itself, where it
  /// ended in one.
  case leftOpen(DatabaseTrouble, runEndedIn: String?)
}

extension StoreError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .emptyBlob: "a living note or a keyring was given an empty blob"
    case .nothingToPutBack: "a put back was given no versions, or a deleted note"
    case .otherEpoch: "a put was made on a keyring answer of another start of the server"
    case .noNextNumber: "no number is left for the note's next save"
    case .noDatabase(let refusal, let command):
      "\(refusal). Of this server `\(command)` is what makes one, and nothing else is: run it only where whoever the notes "
        + "belong to says that no database of notes was ever at this path, or where the steps linked, taken to their end, say "
        + "to make a new, empty database, and in both cases only once the disk that the path belongs on is seen to be mounted"
        + Self.onceTheEmptyFileIsAway(refusal)
    case .nothingInDatabase(let path, let command):
      "\(path) is a database with nothing in it, as a making that was stopped leaves one. Where no database of notes was "
        + "ever at this path, and \(Self.noProgramHasOpen(path)), move it into a new folder, with its -wal, "
        + "which is to have no bytes, its -shm and its -journal, where they are there, and then `\(command)` makes one. "
        + Self.whereOneWas(steps: Self.aWrongFile, whatMakesOne: "`\(command)`")
    case .notNew(let refusal, let path):
      "\(refusal). It was not changed. Where it is the database of notes, start the server, which opens it, unless it runs "
        + "already, and do nothing else. Where no database of notes was ever at this path, as where a making was stopped, and \(Self.noProgramHasOpen(path)), "
        + "move it into a new folder, with its -wal, which is to have no bytes, its -shm and its -journal, where they "
        + "are there, and run this again. "
        + Self.whereOneWas(
          steps: "\(Self.anEmptyFile) for an empty file, or of \(Self.aWrongFile) for any other,",
          whatMakesOne: "this command, run again,")
    case .schemaWithoutStamp(let path, let command):
      "\(path) is not empty and has no form (its PRAGMA user_version is 0), as a database from before this server. This "
        + "server does not read it, and no table and no row in it was changed. Where no database of this server was ever at "
        + "this path, first stop the service, as a start between two moves mixes this file with the new one. An earlier "
        + "server under another unit can have the file open still: where \(Self.noProgramHasOpen(path)), then move the "
        + "file into a new folder, with its -wal, which is to have no bytes, its -shm and its -journal, where they "
        + "are there, each under the name it has, and only then "
        + "make a new, empty database with `\(command)` and start the service. "
        + Self.whereOneWas(steps: Self.aWrongFile, whatMakesOne: "`\(command)`")
    case .formNotRead(let stamp, let path):
      stamp > Store.form
        ? "\(path) is of form \(stamp) (its PRAGMA user_version), later than form \(Store.form), the last this server "
          + "reads: no table and no row in it was changed; start the server that wrote it, or a later one"
        : "\(path) has PRAGMA user_version \(stamp), which no server of this repository wrote: no table and no "
          + "row in it was changed; look at what wrote it"
    case .notWritten(let trouble):
      "\(trouble). Nothing was written. \(Self.endNothing)"
    case .notRead(let trouble): "\(trouble). Nothing was read. \(Self.endNothing)"
    case .notToBeEnded(let trouble): "\(trouble). \(Self.endNothing)"
    case .leftOpen(let trouble, let failure):
      "\(trouble). This server has ended and did not close its database, so that it changed nothing at the path by its end. "
        + "Start nothing on the database, also not by a restart of the machine, and move nothing, before the steps "
        + "linked above are taken"
        + (failure.map { ". The run itself ended in: \($0)" } ?? "")
    }
  }

  /// It stands behind the words of a `DatabaseTrouble`, which have the link.
  private static let endNothing =
    "This server alone may have the last saves: do not stop, restart or end it, and move nothing, before the steps "
    + "linked above are taken"

  private static let anEmptyFile =
    "https://github.com/at-least/one-sqlite#an-empty-file-without-a-log"
  /// The steps hold for each file that stands in the place of a database, a sound database too.
  private static let aWrongFile =
    "https://github.com/at-least/one-sqlite#a-file-that-is-no-database"

  /// What is safe where the rows of a lost database may still be had. OneSQLite says it of a file that it refuses, and not of
  /// one that it opens and this server refuses.
  private static func whereOneWas(steps: String, whatMakesOne: String) -> String {
    "In every other case, as where one was, where a program has the file open, where the -wal has bytes, or where you do not "
      + "know, a program may have its rows still, and a wrong step loses them: until the steps of \(steps) say so, move nothing, make no database and "
      + "end no program that may have it open. Take them in their order, and where they, taken to their end, say to make a "
      + "new, empty database, \(whatMakesOne) makes it"
  }

  private static func onceTheEmptyFileIsAway(_ refusal: SQLiteError) -> String {
    guard case .emptyFile(let path, _) = refusal else { return "" }
    return
      ", and once the empty file was moved into a new folder, which is done only where \(noProgramHasOpen(path))"
  }

  /// The condition under which the file at `path` may be moved away, with the command that tells, as a shell takes it.
  private static func noProgramHasOpen(_ path: String) -> String {
    let word =
      "'" + path.split(separator: "'", omittingEmptySubsequences: false).joined(separator: #"'\''"#)
      + "'"
    return
      "`sudo lsof \(word)` names no program that has it open (it prints nothing then but warnings of other file systems, and "
      + "ends with the exit status 1; without `sudo` it leaves out the programs of other users and does not say so)"
  }
}

/// A row of `notes` that does not read as a note: the page it is on is read for no device until the row is mended. Its
/// words go to the log. Beside the id they may quote a name or a number of `versions`, as the decoder does; a blob is in
/// none, as the database takes a value of its column's type alone and any blob can be read.
struct UnreadableNote: Error, CustomStringConvertible {
  /// The note's id, or how it is told where the id is what cannot be read.
  let note: String
  let column: String
  let cause: any Error

  var description: String {
    "the row of the note \(note) cannot be read, for its column \(column): \(cause)"
  }
}

private struct NoUTF8: Error, CustomStringConvertible {
  var description: String { "it is no UTF-8" }
}

/// Runs `body` over the store on the database at `path`, closed once `body` returns or throws. It is the one way to open a
/// store, so that none is left open: its last saves would be in the `-wal` alone. A database that is not there is refused,
/// and none is made: `makeNewDatabase` does that, and `newOneBy` is the command that has it do so at `path`, for the refusal
/// to name. One line of `log` says what was opened.
///
/// While `body` runs, the database's files are looked at each second, by one task that has ended before the store is closed.
/// Where they were lost under it, or it is damaged, or it is not what the store left, it is not closed: this throws
/// `StoreError.leftOpen`, whatever `body` came to, and the program is to end with `exitStatus(of:)` that.
nonisolated(nonsending) public func withStore<T: Sendable>(
  path: String, newOneBy command: String, log: Logger, _ body: (Store) async throws -> T
) async throws -> T {
  let store = Store(try Store.open(path: path, newOneBy: command))
  // Not a child of this task: what cancels the run does not end the watch before the store's last write
  let watch = Task { await store.watchItsFiles(log: log) }
  let ended: Result<T, any Error>
  do {
    let held = try await store.whatItHolds(path: path, newOneBy: command)
    log.info(
      "opened the database at \(path): living notes: \(held.livingNotes), keyring: \(held.hasAKeyring ? "yes" : "none")"
    )
    ended = .success(try await body(store))
  } catch {
    ended = .failure(error)
  }
  watch.cancel()
  await watch.value
  let failure: (any Error)? = if case .failure(let error) = ended { error } else { nil }
  try await store.close(after: failure, log: log)
  return try ended.get()
}

/// Makes a new, empty database at `path`, where no file is, and closes it; one line of `log` says so. Whatever is there is
/// refused and left as it is. Where the new file is lost or damaged by the close it throws `StoreError.leftOpen`.
public func makeNewDatabase(at path: String, log: Logger) async throws {
  let started = ContinuousClock.now
  let new: SQLiteDatabase
  do {
    new = try SQLiteDatabase(path: path, file: .mustBeNew)
  } catch let refusal {
    guard case .fileExists(let path) = refusal else { throw refusal }
    throw StoreError.notNew(refusal, path: path)
  }
  let database = WatchedDatabase(new)
  do {
    try await Store.makeTables(in: new, by: Store.newDatabase)
  } catch {
    try await database.close(after: error, log: log)
    throw error
  }
  try await database.close(after: nil, log: log)
  let took = Int((ContinuousClock.now - started) / .milliseconds(1))
  log.info("made a new, empty database at \(path) in \(took)ms")
}

/// The server's database: the notes with their change counter, the revisions written beside each change, and the
/// keyring. Every write is one transaction, so the counter cannot race.
public final class Store: Sendable {
  /// The rows in one page of changes, at most.
  static let mostRowsOfAPage = 500

  /// The bytes that the blobs and versions of a page of changes come to, at most, but where its one row alone has more:
  /// the server holds a page whole, as rows and as JSON, for each request it answers side by side. It comes to 2,097 for
  /// each of a page's most rows, so a page of notes whose blobs and versions have more has fewer rows.
  static let mostBytesOfAPage: Int64 = 1 << 20

  private let database: WatchedDatabase

  /// The form of the file this build reads and writes, its `PRAGMA user_version`.
  static let form: Int64 = 1

  /// The texts as their bytes: one that is no UTF-8 is then refused where its row is read, which names the note.
  private static let noteColumns: SQL =
    "CAST(id AS BLOB) AS id, CAST(versions AS BLOB) AS versions, deleted, blob, updated_at"

  /// Over `database`, which is this store's from here on.
  init(_ database: SQLiteDatabase) {
    self.database = WatchedDatabase(database)
  }

  /// Opens the database at `path`, which is to be there.
  fileprivate static func open(path: String, newOneBy command: String) throws -> SQLiteDatabase {
    do {
      return try SQLiteDatabase(path: path, file: .mustExist)
    } catch let refusal {
      switch refusal {
      // With no log named the path leads through a file, and nothing can be made at it
      case .noFile(_, log: .some), .emptyFile:
        throw StoreError.noDatabase(refusal, madeBy: command)
      default: throw refusal
      }
    }
  }

  /// Returns what the database holds, and refuses one that is not of this build's form.
  func whatItHolds(path: String, newOneBy command: String) async throws -> (
    livingNotes: Int64, hasAKeyring: Bool
  ) {
    let (livingNotes, hasAKeyring, keys) = try await database.read { tx in
      let stamp: Int64 = try tx.oneValue("PRAGMA user_version")
      guard stamp == Store.form else {
        guard stamp == 0 else { throw StoreError.formNotRead(stamp: stamp, path: path) }
        throw try tx.oneValue("SELECT count(*) = 0 FROM sqlite_schema")
          ? StoreError.nothingInDatabase(path: path, madeBy: command)
          : .schemaWithoutStamp(path: path, madeBy: command)
      }
      return (
        try tx.oneValue("SELECT count(*) FROM notes WHERE deleted = 0") as Int64,
        try tx.oneValue("SELECT count(*) > 0 FROM keyring") as Bool, try HighestKeys(in: tx)
      )
    }
    await database.note(keys)
    return (livingNotes, hasAKeyring)
  }

  /// What makes a new database of an empty file: its tables, then its stamp.
  static let newDatabase: [SQL] = [
    """
    CREATE TABLE notes (
      id          TEXT PRIMARY KEY,
      save_number INTEGER NOT NULL CHECK (save_number >= 1),
      versions    TEXT NOT NULL,
      seq         INTEGER NOT NULL UNIQUE,
      deleted     INTEGER NOT NULL CHECK (deleted IN (0, 1)),
      blob        BLOB CHECK (length(blob) > 0),
      updated_at  INTEGER NOT NULL,
      CHECK ((blob IS NULL) = (deleted = 1))
    ) STRICT
    """,
    """
    CREATE TABLE revisions (
      note_id     TEXT NOT NULL,
      save_number INTEGER NOT NULL CHECK (save_number >= 1),
      deleted     INTEGER NOT NULL CHECK (deleted IN (0, 1)),
      blob        BLOB CHECK (length(blob) > 0),
      created_at  INTEGER NOT NULL,
      PRIMARY KEY (note_id, save_number),
      CHECK ((blob IS NULL) = (deleted = 1))
    ) STRICT
    """,
    """
    CREATE TABLE keyring (
      id      INTEGER PRIMARY KEY CHECK (id = 1),
      version INTEGER NOT NULL CHECK (version >= 1),
      blob    BLOB NOT NULL CHECK (length(blob) > 0)
    ) STRICT
    """,
    "PRAGMA user_version = \(literal: form)",
  ]

  /// Runs `statements` on a new database's empty file, all in one transaction.
  static func makeTables(in database: SQLiteDatabase, by statements: [SQL]) async throws {
    try await database.write { tx in for statement in statements { try tx.execute(statement) } }
  }

  /// Closes the database: returns once its file is closed and its log file gone, and every later call throws. Where it is not to
  /// be closed it throws (`WatchedDatabase.close`).
  fileprivate func close(after failure: (any Error)?, log: Logger) async throws {
    try await database.close(after: failure, log: log)
  }

  fileprivate func watchItsFiles(log: Logger) async {
    await database.watch(log: log) { () async throws(CancellationError) in
      // It throws where the task is cancelled, and by its type any error
      try? await Task.sleep(for: .seconds(1))
      if Task.isCancelled { throw CancellationError() }
    }
  }

  /// Throws `StoreError.notToBeEnded` where the database's files are lost, or it is damaged: the server is then not to be ended.
  public func lookAtItsFiles() async throws {
    if let trouble = await database.trouble() { throw StoreError.notToBeEnded(trouble) }
  }

  /// The page of the notes changed after `since`: it ends at a page's bound of rows or of bytes, whichever comes first,
  /// and has one row at least where there is one.
  public func changes(since: Int64) async throws -> ChangesPage {
    try await database.read { tx in
      // The sizes first, for which SQLite reads no blob: a row past the bound is never in memory
      let sizes = try tx.rows(
        """
        SELECT seq, octet_length(versions) + COALESCE(octet_length(blob), 0) AS bytes FROM notes
          WHERE seq > \(since) ORDER BY seq LIMIT \(Store.mostRowsOfAPage)
        """)
      var last = since
      var rows = 0
      var bytes: Int64 = 0
      for size in sizes {
        bytes += try size["bytes"]
        guard rows == 0 || bytes <= Store.mostBytesOfAPage else { break }
        last = try size["seq"]
        rows += 1
      }
      let notes = try tx.rows(
        "SELECT \(sql: Store.noteColumns) FROM notes WHERE seq > \(since) AND seq <= \(last) ORDER BY seq"
      ).map(Store.readNote)
      return ChangesPage(
        notes: notes, next: last, more: rows < sizes.count || rows == Store.mostRowsOfAPage)
    }
  }

  /// Writes the note, made from `base`, when there is no row or `base` covers the row's versions. Its versions are then
  /// `base` with its number under `epoch`, or, `sameAsBase`, `base` alone: the very version `base` names, put back.
  ///
  /// `epoch` is this start's, and `actedOn` that of the keyring answer that the sender acted on. Where the two differ the
  /// put is refused, after what is wrong with the put itself and before any row is read.
  public func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, actedOn: Epoch,
    epoch: Epoch, now: Int64
  ) async throws -> WriteResult<SavedVersions, NoteRow> {
    guard content != .living(Data()) else { throw StoreError.emptyBlob }
    guard !sameAsBase || (!base.isEmpty && content != .deleted) else {
      throw StoreError.nothingToPutBack
    }
    guard actedOn == epoch else { throw StoreError.otherEpoch }
    let (deleted, blob) = Store.columns(of: content)
    return try await database.write { tx, keys in
      let stored = try tx.row(
        "SELECT save_number, \(sql: Store.noteColumns) FROM notes WHERE id = \(id)")
      if let current = try stored.map(Store.readNote), !base.covers(current.versions) {
        return .conflict(current: current)
      }
      let lastSaveNumber: Int64 = try stored.map { try $0["save_number"] } ?? 0
      guard let saveNumber = base.nextNumber(over: lastSaveNumber, under: epoch) else {
        throw StoreError.noNextNumber
      }
      let versions = sameAsBase ? base : base.saved(under: epoch, as: saveNumber)
      // COALESCE answers a row for an empty table too
      let seq: Int64 = try tx.oneValue("SELECT COALESCE(MAX(seq), 0) + 1 FROM notes")
      try tx.execute(
        """
        INSERT INTO notes (id, save_number, versions, seq, deleted, blob, updated_at)
          VALUES (\(id), \(saveNumber), \(versions.json), \(seq), \(deleted), \(blob), \(now))
          ON CONFLICT(id) DO UPDATE SET save_number = excluded.save_number,
            versions = excluded.versions, seq = excluded.seq, deleted = excluded.deleted,
            blob = excluded.blob, updated_at = excluded.updated_at
        """)
      keys.notes = seq
      keys.revisions = try tx.insert(
        """
        INSERT INTO revisions (note_id, save_number, deleted, blob, created_at)
          VALUES (\(id), \(saveNumber), \(deleted), \(blob), \(now))
        """)
      return .written(versions)
    }
  }

  /// The keyring, or nil before the first setup.
  public func keyring() async throws -> KeyringRow? {
    try await database.read { tx in try Store.keyring(in: tx) }
  }

  /// Writes the keyring at the next version when the stored one is at `base`. A version says nothing of the database it is
  /// of: `actedOn` and `epoch` are as in `putNote`.
  public func putKeyring(base: Int64, blob: Data, actedOn: Epoch, epoch: Epoch) async throws
    -> WriteResult<Int64, KeyringRow?>
  {
    guard !blob.isEmpty else { throw StoreError.emptyBlob }
    guard actedOn == epoch else { throw StoreError.otherEpoch }
    return try await database.write { tx, keys in
      let stored = try Store.keyring(in: tx)
      guard base == stored?.version ?? 0 else { return .conflict(current: stored) }
      let version = base + 1
      try tx.execute(
        """
        INSERT INTO keyring (id, version, blob) VALUES (1, \(version), \(blob))
          ON CONFLICT(id) DO UPDATE SET version = excluded.version, blob = excluded.blob
        """)
      keys.keyring = version
      return .written(version)
    }
  }

  /// The columns `deleted` and `blob` of a note with `content`.
  private static func columns(of content: NoteContent) -> (deleted: Bool, blob: Data?) {
    switch content {
    case .living(let blob): (false, blob)
    case .deleted: (true, nil)
    }
  }

  private static func readNote(_ row: SQLiteRow) throws -> NoteRow {
    let idBytes: Data = try row["id"]
    guard let id = String(validating: idBytes, as: UTF8.self) else {
      let hex = idBytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
      throw UnreadableNote(note: "whose id has the bytes \(hex)", column: "id", cause: NoUTF8())
    }
    func column<Value>(
      _ name: String, _ read: (_ name: String) throws -> Value
    ) throws(UnreadableNote) -> Value {
      do {
        return try read(name)
      } catch {
        throw UnreadableNote(note: id, column: name, cause: error)
      }
    }
    let versions = try column("versions") { name in
      try JSONDecoder().decode(SavedVersions.self, from: row[name])
    }
    let deleted: Bool = try column("deleted") { try row[$0] }
    let content: NoteContent = deleted ? .deleted : .living(try column("blob") { try row[$0] })
    let updatedAt: Int64 = try column("updated_at") { try row[$0] }
    return NoteRow(id: id, versions: versions, content: content, updatedAt: updatedAt)
  }

  private static func keyring(in tx: SQLiteReadTx) throws -> KeyringRow? {
    try tx.row("SELECT version, blob FROM keyring WHERE id = 1").map { row in
      let version: Int64 = try row["version"]
      let blob: Data = try row["blob"]
      return KeyringRow(version: version, blob: blob)
    }
  }
}
