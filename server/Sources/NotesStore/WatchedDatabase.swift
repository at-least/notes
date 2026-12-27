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
  /// A read or a write failed as by a damaged file.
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

/// The database that a store serves, and the store's one way to it. Once a file of it was seen lost, or a read or a write failed
/// as by a damaged file, no write is confirmed any more until the program's end, whatever a later look finds: what is written
/// then can be lost without an error.
struct WatchedDatabase: Sendable {
  private let database: SQLiteDatabase
  private let met = TroubleMet()

  /// `database` is this one's to close from here on.
  init(_ database: SQLiteDatabase) {
    self.database = database
  }

  func read<T: Sendable>(_ body: @Sendable (SQLiteReadTx) throws -> T) async throws -> T {
    try await notingDamage { try await database.read(body) }
  }

  /// One transaction, rolled back where `body` throws, and with `StoreError.notWritten` where there is trouble by its end.
  func write<T: Sendable>(_ body: @Sendable (SQLiteWriteTx) throws -> T) async throws -> T {
    try await notingDamage {
      try await database.write { tx in
        if met.first != nil { try refuseWhereThereIsTrouble(tx) }
        let value: T
        do {
          value = try body(tx)
        } catch {
          // Before this turn ends: the next write's may begin before the caller of this one goes on
          noteIfDamage(error)
          throw error
        }
        try refuseWhereThereIsTrouble(tx)
        return value
      }
    }
  }

  private func refuseWhereThereIsTrouble(_ tx: borrowing SQLiteWriteTx) throws {
    let lost = try tx.lostFiles()
    if !lost.isEmpty {
      met.note(.wasLost(lost))
      throw StoreError.notWritten(.lost(lost))
    }
    if let trouble = met.first { throw StoreError.notWritten(trouble) }
  }

  private func notingDamage<T: Sendable>(_ call: () async throws -> T) async throws -> T {
    do {
      return try await call()
    } catch {
      noteIfDamage(error)
      throw error
    }
  }

  /// It takes every error by which OneSQLite counts the file as damaged, and copies its log into it no more until the close.
  /// The code 267, of a full-text index, is taken too, though OneSQLite does not count it: this database has no such index.
  private func noteIfDamage(_ error: any Error) {
    if case SQLiteError.failed(let failure) = error, failure.isOfDamagedFiles {
      met.note(.damaged(.failed(failure)))
    }
  }

  /// Nil where all is well. It asks the system for the three files at their paths, and SQLite for no row, no transaction and no
  /// lock. It waits only where each of the readers is in a read.
  func trouble() async -> DatabaseTrouble? {
    // In a task of its own: a caller that was cancelled is to be told what is so all the same, and not that it was cancelled
    switch await Task(operation: { try await database.lostFiles() }).result {
    case .success(let files) where files.isEmpty: return met.first
    case .success(let files):
      met.note(.wasLost(files))
      return .lost(files)
    case .failure(let error): return .notKnown("\(error)")
    }
  }

  /// Looks at the files again and again, so that a file which is replaced and put back between two saves is met too, until
  /// `untilTheNextLook` throws, as a sleep does in a task that is cancelled. What it finds is a line of `log` once, however many
  /// looks find it.
  func watch(log: Logger, untilTheNextLook: () async throws -> Void) async {
    var said: [DatabaseTrouble] = []
    while (try? await untilTheNextLook()) != nil {
      guard let trouble = await trouble(), !said.contains(trouble) else { continue }
      said.append(trouble)
      log.error("watch the database's files: \(StoreError.notToBeEnded(trouble))")
    }
  }

  /// Closes the database once every call has returned. Where there is trouble it does not, and throws `StoreError.leftOpen`: a
  /// close can write the log into another file, or delete the log at the path.
  ///
  /// `failure` is what the run over the database ended in, where it ended in an error.
  func close(after failure: (any Error)?) async throws(StoreError) {
    guard let trouble = await troubleThatForbidsTheClose() else { return }
    // OneSQLite closes a database that is let go, after another look at the files: where a lost one is back by then, or that look
    // goes through where the last one failed, it can write the log into the file. So the database is held until the process ends.
    // After damage OneSQLite would keep it open by itself, with a line of its own on the standard error, before or behind the
    // server's last line, which `scripts/deploy.sh` sends its reader to
    _ = unsafe Unmanaged.passRetained(database)
    throw .leftOpen(trouble, runEndedIn: failure.map { "\($0)" })
  }

  /// Nil where the database is closed.
  private func troubleThatForbidsTheClose() async -> DatabaseTrouble? {
    // OneSQLite is not asked to close then: it looks at the files as they are now, and would close where a lost one is back
    if let before = met.first { return await trouble() ?? before }
    switch await database.close() {
    case .closed: return nil
    case .stillOpen(let files): return .lost(files)
    // Not asked again: nobody waits here for a second look, and the log that stays beside its file is read by the next open
    case .stillOpenAsTheLookFailed(let error): return .notKnown("\(error)")
    case .stillOpenAsAFileIsDamaged(let error): return .damaged(error)
    }
  }
}

/// The first trouble that was met, which stays until the program ends.
private final class TroubleMet: Sendable {
  // one-owner: synchronous-caller: OneSQLite calls a write's body on the writer's thread and waits for it, and the body asks here in its own turn, where it may await nothing
  private let kept = Mutex<DatabaseTrouble?>(nil)

  var first: DatabaseTrouble? { kept.withLock { $0 } }

  func note(_ trouble: DatabaseTrouble) {
    kept.withLock { if $0 == nil { $0 = trouble } }
  }
}
