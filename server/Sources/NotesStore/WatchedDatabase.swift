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
  /// A call has met a damaged file since the open, one that told its caller nothing of it too (`SQLiteDatabase.damageMet`).
  case damaged(SQLiteError)
  /// The look itself failed, for this reason.
  case notKnown(String)
}

extension DatabaseTrouble: CustomStringConvertible {
  /// OneSQLite's words whole, on one line, with no end. They have the link to the steps that are taken first.
  public var description: String {
    switch self {
    case .lost(let files): Self.words(of: files)
    case .wasLost(let files):
      "an earlier look at the database's files said: \(Self.words(of: files)). By the last look they are at their paths again, "
        + "and another program can have written into them meanwhile"
    case .damaged(let error): "\(error)"
    case .notKnown(let reason): "whether the database's files are lost could not be seen: \(reason)"
    }
  }

  private static func words(of files: [SQLiteLostFile]) -> String {
    files.map { "\($0)" }.joined(separator: "; ")
  }
}

/// The database that a store serves, and the store's one way to it. Once a file of it was seen lost, or a call has met a damaged
/// one, no write is confirmed any more until the program's end, whatever a later look finds: what is written then can be lost
/// without an error.
struct WatchedDatabase: Sendable {
  private let database: SQLiteDatabase
  private let lossSeen = LossSeen()

  /// `database` is this one's to close from here on.
  init(_ database: SQLiteDatabase) {
    self.database = database
  }

  /// What is known without a look at the files, nil where that is nothing. Damage comes before a loss that is over: that one was
  /// told by whatever saw it, and of the damage nothing may have been told yet.
  ///
  /// OneSQLite notes the damage while SQLite is still in the statement that met it, so before the turn of that write ends and the
  /// next one's begins.
  private var known: DatabaseTrouble? {
    database.damageMet.map(DatabaseTrouble.damaged) ?? lossSeen.first.map(DatabaseTrouble.wasLost)
  }

  func read<T: Sendable>(_ body: @Sendable (SQLiteReadTx) throws -> T) async throws -> T {
    try await database.read(body)
  }

  /// One transaction, rolled back where `body` throws, and with `StoreError.notWritten` where there is trouble by its end. One that
  /// is called while trouble is known begins none: it would wait for a lock that another program holds, and each write behind it too.
  ///
  /// What is left is a write that waits already, for its turn or for the lock, as the trouble is met: it may still begin its
  /// transaction, and `body` does not run then.
  func write<T: Sendable>(_ body: @Sendable (SQLiteWriteTx) throws -> T) async throws -> T {
    if let trouble = await troubleWhereSomeIsKnown() { throw StoreError.notWritten(trouble) }
    do {
      return try await database.write { tx in
        if known != nil { try refuseWhereThereIsTrouble(tx) }
        let value = try body(tx)
        try refuseWhereThereIsTrouble(tx)
        return value
      }
    } catch SQLiteError.busy(let failure) {
      // The lock is not what a person is to look at then
      if let trouble = await troubleWhereSomeIsKnown() { throw StoreError.notWritten(trouble) }
      throw SQLiteError.busy(failure)
    }
  }

  private func refuseWhereThereIsTrouble(_ tx: borrowing SQLiteWriteTx) throws {
    let lost = try tx.lostFiles()
    if !lost.isEmpty {
      lossSeen.note(lost)
      throw StoreError.notWritten(.lost(lost))
    }
    if let known { throw StoreError.notWritten(known) }
  }

  /// What is so now, by a look at the files, where trouble is known already: a file that is still lost is told from one that is back.
  /// Nil where none is known, and no look is taken then.
  private func troubleWhereSomeIsKnown() async -> DatabaseTrouble? {
    guard let known else { return nil }
    return await trouble() ?? known
  }

  /// Nil where all is well. It asks the system for the three files at their paths, and SQLite for no row, no transaction and no
  /// lock. It waits only where each of the readers is in a read.
  func trouble() async -> DatabaseTrouble? {
    // In a task of its own: a caller that was cancelled is to be told what is so all the same, and not that it was cancelled
    switch await Task(operation: { try await database.lostFiles() }).result {
    case .success(let files) where files.isEmpty: return known
    case .success(let files):
      lossSeen.note(files)
      return .lost(files)
    case .failure(let error): return .notKnown("\(error)")
    }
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
  /// `failure` is what the run over the database ended in, where it ended in an error.
  func close(after failure: (any Error)?) async throws(StoreError) {
    guard let trouble = await closeOrTellWhyNot() else { return }
    // OneSQLite closes a database that is let go, after another look at the files: where a lost one is back by then, or that look
    // goes through where the last one failed, it can write the log into the file. So the database is held until the process ends.
    // After damage OneSQLite would keep it open by itself, with a line of its own on the standard error, before or behind the
    // server's last line, which `scripts/deploy.sh` sends its reader to
    _ = unsafe Unmanaged.passRetained(database)
    throw .leftOpen(trouble, runEndedIn: failure.map { "\($0)" })
  }

  /// Nil where it closed the database, and why it did not where it is open still.
  private func closeOrTellWhyNot() async -> DatabaseTrouble? {
    // Returns once every write called before has ended, one whose caller was cancelled too: what it met is known then. In a task of
    // its own, as in `trouble()`, so that no `CancellationError` comes of it. The one error left is `SQLiteError.closed`, where
    // another close is under way or has ended, and `database.close()` waits for that one and gives its answer. So nothing hangs on
    // the result
    _ = await Task { try await database.pagesWritten() }.result
    // OneSQLite is not asked to close then: it looks at the files as they are now, and would close where a lost one is back
    if let trouble = await troubleWhereSomeIsKnown() { return trouble }
    switch await database.close() {
    case .closed: return nil
    case .stillOpen(let files): return .lost(files)
    // Not asked again: nobody waits here for a second look, and the log that stays beside its file is read by the next open
    case .stillOpenAsTheLookFailed(let error): return .notKnown("\(error)")
    case .stillOpenAsAFileIsDamaged(let error): return .damaged(error)
    }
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
