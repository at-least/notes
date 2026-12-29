import Logging
public import OneSQLite
import Synchronization

/// Why a program that has a database open is not to be ended before a person has taken the steps, nor to close it where it is
/// ended all the same: it may be the only one that has the last saves.
public enum DatabaseTrouble: Error, Equatable, Sendable {
  /// By a look at the files now.
  case lost([SQLiteLostFile])
  /// By a look before, while the last one found every file at its path again. Another program can have opened the path
  /// meanwhile, and OneSQLite's README has what a program writes after such a return be lost.
  case wasLost([SQLiteLostFile])
  /// A call has met a damaged file since the open, one that told its caller nothing of it too (`SQLiteDatabase.damageMet`), and what
  /// a look at the files found besides. The two are told together, as they ask for different things of a person: after damage a
  /// copy of the database can cost rows, by OneSQLite's README, where after a loss alone it can save them. A loss that is over is not
  /// told beside damage.
  case damaged(SQLiteError, LookAtTheFiles)
  /// The look itself failed, for this reason.
  case notKnown(String)
  /// The files are at their paths and no call has met damage, and the database is not what the store left, by what was asked of it
  /// right before its close.
  case notAsLeft(WrongAnswer)
}

/// What the last questions to a database came to where it is not to be closed. A file that was written over in its place, as by `cp`,
/// is told by these alone.
public enum WrongAnswer: Equatable, Sendable {
  /// The highest key of `table` is lower than the highest that was read or confirmed since the open, and no key of it is ever
  /// taken back.
  case lowerKey(table: String, found: Int64, noted: Int64)
  /// The lines of SQLite's check of the pages, but `ok` and those that a whole file gives too.
  case damagedPages([String])
  /// The check came to its bound of lines (`WatchedDatabase.mostLinesOfTheCheck`), each of them one that a whole file gives too. SQLite
  /// ends it there, so nobody knows what the rest of the file holds.
  case checkEndedAtItsBound([String])
  /// They could not be asked, for this reason.
  case notAsked(String)
}

/// What one look for the database's three files came to.
public enum LookAtTheFiles: Equatable, Sendable {
  case eachIsAtItsPath
  case lost([SQLiteLostFile])
  /// For this reason, so whether a file is lost is not known.
  case failed(String)
}

extension DatabaseTrouble: CustomStringConvertible {
  /// OneSQLite's words whole, on one line, with no end. They have the link to the steps that are taken first.
  public var description: String {
    switch self {
    case .lost(let files): Self.words(of: files)
    case .wasLost(let files):
      "an earlier look at the database's files said: \(Self.words(of: files)). By the last look they are at their paths again, "
        + "and another program can have written into them meanwhile"
    case .damaged(let error, .eachIsAtItsPath): "\(error)"
    case .damaged(let error, .lost(let files)):
      "\(error). Besides, by a look at the database's files: \(Self.words(of: files))"
    case .damaged(let error, .failed(let reason)):
      "\(error). Besides, \(Self.words(ofALookThatFailed: reason))"
    case .notKnown(let reason): Self.words(ofALookThatFailed: reason)
    case .notAsLeft(let answer):
      "\(answer). What to do is in https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database"
    }
  }

  private static func words(ofALookThatFailed reason: String) -> String {
    "whether the database's files are lost could not be seen: \(reason)"
  }

  private static func words(of files: [SQLiteLostFile]) -> String {
    files.map { "\($0)" }.joined(separator: "; ")
  }
}

extension WrongAnswer: CustomStringConvertible {
  /// One line, with no end and no link.
  public var description: String {
    switch self {
    case .lowerKey(let table, let found, let noted):
      "the highest key in the table \(table) is \(found), and it was \(noted) before, which nothing of this server takes back: an "
        + "older copy was written over the database's file while it was open, as `cp` does"
    case .damagedPages(let lines):
      "SQLite's check of the database's pages (PRAGMA quick_check) said: \(Self.first(of: lines)). Another file was written over the "
        + "database's own while it was open, as `cp` does, or its disk gives other bytes than were written"
    case .checkEndedAtItsBound(let lines):
      "SQLite's check of the database's pages (PRAGMA quick_check) ended at its bound of \(lines.count) lines, so the rest of the file was "
        + "not looked at and can be damaged. The lines are of rows that break a rule of their table: \(Self.first(of: lines)). Look at what wrote "
        + "these rows"
    case .notAsked(let reason):
      "whether the database is still what this server left could not be asked: \(reason)"
    }
  }

  /// Some lines of the check have a line break in them.
  private static func first(of lines: [String]) -> String {
    let most = 3
    let named = lines.prefix(most).map {
      $0.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
    return named.joined(separator: "; ")
      + (lines.count > most ? "; and \(lines.count - most) lines more" : "")
  }
}

/// The highest key of each table, 0 where it has no row. Each only grows: no row of `notes` or `revisions` is ever deleted, a save
/// takes the next `seq` for its note and adds one revision, whose key is SQLite's own `rowid`, and each keyring has the next version.
struct HighestKeys: Equatable, Sendable {
  var notes: Int64 = 0
  var revisions: Int64 = 0
  var keyring: Int64 = 0

  /// Of no table, as before a write has written a row.
  init() {}

  init(in tx: borrowing SQLiteReadTx) throws {
    notes = try tx.oneValue("SELECT COALESCE(max(seq), 0) FROM notes")
    revisions = try tx.oneValue("SELECT COALESCE(max(rowid), 0) FROM revisions")
    keyring = try tx.oneValue("SELECT COALESCE(max(version), 0) FROM keyring")
  }

  /// The higher of each two: an older file gives lower ones with no error, which are not to stand in the place of those noted.
  func raised(by other: HighestKeys) -> HighestKeys {
    var raised = self
    raised.notes = max(notes, other.notes)
    raised.revisions = max(revisions, other.revisions)
    raised.keyring = max(keyring, other.keyring)
    return raised
  }

  /// The first table whose key is lower here than in `noted`.
  func lower(than noted: HighestKeys) -> WrongAnswer? {
    for (table, found, noted) in [
      ("notes", notes, noted.notes), ("revisions", revisions, noted.revisions),
      ("keyring", keyring, noted.keyring),
    ] where found < noted {
      return .lowerKey(table: table, found: found, noted: noted)
    }
    return nil
  }
}

/// The one owner of the highest keys that were read as the store was opened or were confirmed since.
private actor NotedKeys {
  /// Nil before the first, as for a database that was refused, which may have no such table.
  private(set) var highest: HighestKeys?

  func note(_ keys: HighestKeys) { highest = highest?.raised(by: keys) ?? keys }
}

/// The database that a store serves, and the store's one way to it. Once a file of it was seen lost, or a call has met a damaged
/// one, no write is confirmed any more until the program's end, whatever a later look finds: what is written then can be lost
/// without an error.
struct WatchedDatabase: Sendable {
  private let database: SQLiteDatabase
  private let lossSeen = LossSeen()
  private let notedKeys = NotedKeys()

  /// `database` is this one's to close from here on.
  init(_ database: SQLiteDatabase) {
    self.database = database
  }

  /// Whether there is trouble without a look at the files. Once true it stays so.
  ///
  /// OneSQLite notes the damage while SQLite is still in the statement that met it, so before the turn of that write ends and the
  /// next one's begins.
  private var isTroubleKnown: Bool { database.damageMet != nil || lossSeen.first != nil }

  /// The one place that says what is so, by all that is known and `look`, which was taken just now. Nil where all is well.
  private func trouble(by look: LookAtTheFiles) -> DatabaseTrouble? {
    if case .lost(let files) = look { lossSeen.note(files) }
    if let damage = database.damageMet { return .damaged(damage, look) }
    return switch look {
    case .eachIsAtItsPath: lossSeen.first.map(DatabaseTrouble.wasLost)
    case .lost(let files): .lost(files)
    case .failed(let reason): .notKnown(reason)
    }
  }

  /// One snapshot. Once a call has met a damaged file none is begun, and `StoreError.notRead` is thrown: each read can have SQLite let
  /// go of pages that this process alone still has, and can give older rows with no error. One that waited for its turn as the
  /// damage was met does not run its `body`. Over a lost file reads go on, as the files that are open are whole.
  func read<T: Sendable>(_ body: @Sendable (SQLiteReadTx) throws -> T) async throws -> T {
    if let damage = database.damageMet {
      throw StoreError.notRead(.damaged(damage, await lookAtTheFiles()))
    }
    return try await database.read { tx in
      if let damage = database.damageMet {
        throw StoreError.notRead(.damaged(damage, Self.look { try tx.lostFiles() }))
      }
      return try body(tx)
    }
  }

  /// Notes the highest keys that a read gave as the store was opened. So a server that wrote nothing since compares with these.
  func note(_ keys: HighestKeys) async { await notedKeys.note(keys) }

  /// One transaction, rolled back where `body` throws, and with `StoreError.notWritten` where there is trouble by its end. One that
  /// is called while trouble is known begins none: it would wait for a lock that another program holds, and each write behind it too.
  ///
  /// What is left is a write that waits already, for its turn or for the lock, as the trouble is met: it may still begin its
  /// transaction, and `body` does not run then.
  ///
  /// `body` sets the key of each table that it wrote a row of, and they are noted once the transaction was confirmed, so before
  /// this returns. They are not read here: the pages which that takes stay in the memory of the connection that writes, and a later
  /// write that finds each page there does not meet that its file was written over.
  func write<T: Sendable>(
    _ body: @Sendable (SQLiteWriteTx, _ keys: inout HighestKeys) throws -> T
  ) async throws -> T {
    if let trouble = await troubleWhereSomeIsKnown() { throw StoreError.notWritten(trouble) }
    do {
      let (value, keys) = try await database.write { tx in
        if isTroubleKnown { try refuseWhereThereIsTrouble(tx) }
        var keys = HighestKeys()
        let value = try body(tx, &keys)
        try refuseWhereThereIsTrouble(tx)
        return (value, keys)
      }
      await notedKeys.note(keys)
      return value
    } catch SQLiteError.busy(let failure) {
      // The lock is not what a person is to look at then
      if let trouble = await troubleWhereSomeIsKnown() { throw StoreError.notWritten(trouble) }
      throw SQLiteError.busy(failure)
    }
  }

  /// A look that fails is thrown as the error it is, which refuses the write as well, but where damage is known: that is told then.
  private func refuseWhereThereIsTrouble(_ tx: borrowing SQLiteWriteTx) throws {
    let look: LookAtTheFiles
    do {
      look = Self.look(thatFound: try tx.lostFiles())
    } catch {
      guard database.damageMet != nil else { throw error }
      look = .failed("\(error)")
    }
    if let trouble = trouble(by: look) { throw StoreError.notWritten(trouble) }
  }

  /// What is so now, by a look at the files, where trouble is known already: a file that is still lost is told from one that is back.
  /// Nil where none is known, and no look is taken then.
  private func troubleWhereSomeIsKnown() async -> DatabaseTrouble? {
    guard isTroubleKnown else { return nil }
    return await trouble()
  }

  /// Nil where all is well. It asks the system for the three files at their paths, and SQLite for no row, no transaction and no
  /// lock. It waits only where each of the readers is in a read.
  func trouble() async -> DatabaseTrouble? { trouble(by: await lookAtTheFiles()) }

  private func lookAtTheFiles() async -> LookAtTheFiles {
    // In a task of its own: a caller that was cancelled is to be told what is so all the same, and not that it was cancelled
    switch await Task(operation: { try await database.lostFiles() }).result {
    case .success(let files): Self.look(thatFound: files)
    case .failure(let error): .failed("\(error)")
    }
  }

  /// The look inside a transaction, where one that fails is told with what is known already.
  private static func look(by lostFiles: () throws -> [SQLiteLostFile]) -> LookAtTheFiles {
    do { return look(thatFound: try lostFiles()) } catch { return .failed("\(error)") }
  }

  private static func look(thatFound files: [SQLiteLostFile]) -> LookAtTheFiles {
    files.isEmpty ? .eachIsAtItsPath : .lost(files)
  }

  /// Looks at the files again and again, so that a file which is replaced and put back between two saves is met too, until
  /// `untilTheNextLook` throws. That is a cancellation by its type, so that no other error can end the watch, which would end it
  /// without a word. What it finds is a line of `log` once, however many looks find it.
  func watch(log: Logger, untilTheNextLook: () async throws(CancellationError) -> Void) async {
    var said: [DatabaseTrouble] = []
    while true {
      do { try await untilTheNextLook() } catch { return }
      guard let trouble = await trouble(), !said.contains(trouble) else { continue }
      said.append(trouble)
      log.error("watch the database's files: \(StoreError.notToBeEnded(trouble))")
    }
  }

  /// Closes the database once every call has returned. Where there is trouble it does not, and throws `StoreError.leftOpen`: a
  /// close can write the log into another file, or delete the log at the path.
  ///
  /// A loss that a write meets which was called before this is told, also where the file is back by the end of that write. What is
  /// left is a loss that is over before OneSQLite's look, and that one of these alone has met: a write that is called after this
  /// was, a `trouble()` that is still under way, or nobody.
  ///
  /// The keys of a write are noted after its transaction has ended, and this waits for the transaction alone. So a write whose caller still
  /// runs as this is called may have its keys left out of what the file is compared with. No program does that: the server's run
  /// returns once each request's task has ended, and `withStore` calls this after it.
  ///
  /// It reads the whole file before (`whatIsNotAsLeft`), which takes as long as the disk needs for that, through a second open of the
  /// files, which is closed before the database is.
  ///
  /// `failure` is what the run over the database ended in, where it ended in an error.
  func close(after failure: (any Error)?, log: Logger) async throws(StoreError) {
    guard let trouble = await closeOrTellWhyNot(log: log) else { return }
    // OneSQLite closes a database that is let go, after another look at the files: where a lost one is back by then, or that look
    // goes through where the last one failed, it can write the log into the file. So the database is held until the process ends.
    // After damage OneSQLite would keep it open by itself, with a line of its own on the standard error, before or behind the
    // server's last line, which `scripts/deploy.sh` sends its reader to
    _ = unsafe Unmanaged.passRetained(database)
    throw .leftOpen(trouble, runEndedIn: failure.map { "\($0)" })
  }

  /// Nil where it closed the database, and why it did not where it is open still.
  private func closeOrTellWhyNot(log: Logger) async -> DatabaseTrouble? {
    // Returns once every write called before has ended, one whose caller was cancelled too: what it met is known then. In a task of
    // its own, as in `trouble()`, so that no `CancellationError` comes of it. The one error left is `SQLiteError.closed`, where
    // another close is under way or has ended, and `database.close()` waits for that one and gives its answer. So nothing hangs on
    // the result
    _ = await Task { try await database.pagesWritten() }.result
    // Neither the questions nor the close come where there is trouble: the questions read so many pages that a connection lets go of
    // those which its memory alone has by then, and OneSQLite's close looks at the files as they are now, and would close where a
    // lost one is back
    if let trouble = await trouble() { return trouble }
    let last = await whatIsNotAsLeft(log: log)
    if let trouble = last.trouble { return trouble }
    switch await database.close() {
    case .closed:
      for line in last.excused {
        log.warning(
          "close the database: PRAGMA quick_check said: \(line). The row is there and the file is whole, so the database was closed all the same: look at what wrote the row"
        )
      }
      return nil
    case .stillOpen(let files): return .lost(files)
    // Not asked again: nobody waits here for a second look, and the log that stays beside its file is read by the next open
    case .stillOpenAsTheLookFailed(let error): return .notKnown("\(error)")
    // It says so of a database that has lost a file besides too, and names none
    case .stillOpenAsAFileIsDamaged(let error): return .damaged(error, await lookAtTheFiles())
    }
  }

  /// SQLite ends its check at this many lines, and at a hundred where no bound is given. The lines are held in memory.
  static let mostLinesOfTheCheck = 100

  /// What the last questions came to: why the database is not to be closed, nil where nothing is wrong, and the lines of SQLite's
  /// check that a whole file gives too, none where something is wrong.
  private typealias LastAnswer = (trouble: DatabaseTrouble?, excused: [String])

  /// Whether the file is still the one that was read and written, which no look and no call may tell where an older copy was
  /// written over it in its place: the close would write the log into that copy. It is, by the highest key of each table and then
  /// by a check of every page: a save after such a copy makes the keys look right.
  ///
  /// The connections of `database` can answer from pages that they have in their memory from before the copy, so a second database
  /// on the same files, whose memory is empty, is what is believed. `database` is asked for its keys first, by a read of a few
  /// pages: a log that was emptied under it is met there, in OneSQLite's words for it.
  ///
  /// Not told are a copy that is whole and whose keys are as high, as one made after the last save, and a copy that comes once the
  /// reading is over. A copy is no trouble where the log still has every page that changed since it was made: the close then
  /// writes them into it, and the file is whole.
  private func whatIsNotAsLeft(log: Logger) async -> LastAnswer {
    // Nothing is noted of a database that is being made or was refused at the start. Neither was served, so its connections have
    // read next to nothing, and the file can be one that no second database opens
    guard let noted = await notedKeys.highest else {
      return await answer(to: { tx in try Self.whatThePagesSay(tx) }, from: database)
    }
    let started = ContinuousClock.now
    log.info("reading every page of the database, to see that it is whole before it is closed")
    let last = await whatTheFilesSay(noted: noted)
    let took = Int((ContinuousClock.now - started) / .milliseconds(1))
    log.info("the reading before the close ended after \(took)ms")
    return last
  }

  private func whatTheFilesSay(noted: HighestKeys) async -> LastAnswer {
    let asked = await Task {
      try await database.read { tx -> (lower: WrongAnswer?, path: String) in
        (
          try HighestKeys(in: tx).lower(than: noted),
          try tx.oneValue("SELECT file FROM pragma_database_list WHERE name = 'main'")
        )
      }
    }.result
    let path: String
    switch asked {
    case .success(let answer):
      if let lower = answer.lower { return (.notAsLeft(lower), []) }
      path = answer.path
    case .failure(let error): return (await trouble(by: error, of: database), [])
    }
    let second: SQLiteDatabase
    do {
      second = try SQLiteDatabase(path: path, file: .mustExist)
    } catch {
      if let trouble = await trouble() { return (trouble, []) }
      // Such a copy is no database with a log by its first page. Once the log is empty SQLite would have to write there that it is,
      // which the connections of `database` hold off by their lock: it waits for them and gives up
      return (
        .notAsLeft(
          .notAsked(
            "the database could not be opened a second time, as where a copy by `VACUUM INTO` was written over its file: \(error)"
          )), []
      )
    }
    let last = await whatTheSecondSays(second, noted: noted)
    // Let go, it would close itself, and where it has another file open than `database` it can write the log at the path into that
    // one. So it is held until the process ends, as `database` is
    if last.trouble != nil { _ = unsafe Unmanaged.passRetained(second) }
    return last
  }

  /// Closes `second` where nothing is wrong. SQLite copies no log and deletes none then, as `database` has the same files open.
  private func whatTheSecondSays(_ second: SQLiteDatabase, noted: HighestKeys) async -> LastAnswer {
    // Another file can have come to the path since the look before, and `second` has that one open then
    if let trouble = await trouble() { return (trouble, []) }
    let last = await answer(
      to: { tx in
        if let lower = try HighestKeys(in: tx).lower(than: noted) { return (lower, []) }
        return try Self.whatThePagesSay(tx)
      }, from: second)
    guard last.trouble == nil else { return last }
    return switch await second.close() {
    case .closed: last
    // As where its file was at the path for the moment of the open alone
    case .stillOpen(let files): (.lost(files), [])
    case .stillOpenAsTheLookFailed(let error): (.notKnown("\(error)"), [])
    case .stillOpenAsAFileIsDamaged(let error): (.damaged(error, await lookAtTheFiles()), [])
    }
  }

  private static func whatThePagesSay(_ tx: borrowing SQLiteReadTx) throws -> (
    wrong: WrongAnswer?, excused: [String]
  ) {
    let lines: [String] = try tx.values(
      #"SELECT "quick_check" FROM pragma_quick_check(\#(mostLinesOfTheCheck))"#)
    // An `ok` is the one line of a whole file
    let said = lines.filter { $0 != "ok" }
    let damaged = said.filter { !isOfARowThatBreaksARule($0) }
    guard damaged.isEmpty else { return (.damagedPages(damaged), []) }
    guard said.count < mostLinesOfTheCheck else { return (.checkEndedAtItsBound(said), []) }
    return (nil, said)
  }

  /// In a task of its own, as in `trouble()`.
  private func answer(
    to question:
      @escaping @Sendable (SQLiteReadTx) throws -> (
        wrong: WrongAnswer?, excused: [String]
      ), from asked: SQLiteDatabase
  ) async -> LastAnswer {
    switch await Task(operation: { try await asked.read(question) }).result {
    case .success(let answer): (answer.wrong.map(DatabaseTrouble.notAsLeft), answer.excused)
    case .failure(let error): (await trouble(by: error, of: asked), [])
    }
  }

  /// What a question to `asked` that ended in `error` comes to.
  private func trouble(by error: any Error, of asked: SQLiteDatabase) async -> DatabaseTrouble? {
    // Another close is under way or has ended, whose answer `database.close()` gives
    if case SQLiteError.closed = error { return nil }
    if let damage = asked.damageMet { return .damaged(damage, await lookAtTheFiles()) }
    return .notAsLeft(.notAsked("\(error)"))
  }

  /// The one kind of line that OneSQLite's README excuses and this database can have: it has no full-text index.
  private static func isOfARowThatBreaksARule(_ line: String) -> Bool {
    line.hasPrefix("CHECK constraint failed in ") || line.hasPrefix("NULL value in ")
  }
}

/// The first files that were seen lost, which stay until the program ends. OneSQLite tells of a loss only as long as it lasts.
private final class LossSeen: Sendable {
  // one-owner: synchronous-caller: OneSQLite calls a write's body on the writer's thread and waits for it, and the body asks here in its own turn, where it may await nothing
  private let kept = Mutex<[SQLiteLostFile]?>(nil)

  var first: [SQLiteLostFile]? { kept.withLock { $0 } }

  func note(_ files: [SQLiteLostFile]) {
    kept.withLock { if $0 == nil { $0 = files } }
  }
}
