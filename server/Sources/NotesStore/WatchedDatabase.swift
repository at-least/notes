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
  /// OneSQLite's words whole, on one line, with no end.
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

  private func noteIfDamage(_ error: any Error) {
    if let error = error as? SQLiteError, error.isOfARefusedDatabase { met.note(.damaged(error)) }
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
  /// close can write the log into another file, or delete the log at the path. The database then stays open until the process
  /// ends, whoever lets go of it, as a `SQLiteDatabase` that is let go closes itself.
  ///
  /// `failure` is what the run over the database ended in, where it ended in an error.
  func close(after failure: (any Error)?) async throws(StoreError) {
    guard let trouble = await trouble() else { return await database.close() }
    _ = unsafe Unmanaged.passRetained(database)
    throw .leftOpen(trouble, runEndedIn: failure.map { "\($0)" })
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
