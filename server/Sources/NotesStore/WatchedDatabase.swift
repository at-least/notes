public import OneSQLite

/// Why a program that has a database open is not to be ended before a person has taken the steps, nor to close it where it is
/// ended all the same: it may be the only one that has the last saves.
public enum DatabaseTrouble: Error, Equatable, Sendable {
  /// By a look at the files now.
  case lost([SQLiteLostFile])
  /// By a look before, while the last one found every file at its path again: another file was at a path, or the database's
  /// own was emptied. Another program can have written into either meanwhile.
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

/// The database that a store serves, and the store's one way to it. Every write ends with the look at its files, so that none is
/// confirmed into a file that is gone, and every failure that tells of a damaged file is remembered for the database's end.
struct WatchedDatabase: Sendable {
  private let database: SQLiteDatabase
  private let met = TroubleMet()

  /// `database` is this one's to close from here on.
  init(_ database: SQLiteDatabase) {
    self.database = database
  }

  func read<T: Sendable>(_ body: @Sendable (SQLiteReadTx) throws -> T) async throws -> T {
    try await remembering { try await database.read(body) }
  }

  /// One transaction, rolled back where `body` throws, and with `StoreError.filesLost` where one of the database's files is lost
  /// by its end.
  func write<T: Sendable>(_ body: @Sendable (SQLiteWriteTx) throws -> T) async throws -> T {
    try await remembering {
      try await database.write { tx in
        let value = try body(tx)
        let lost = try tx.lostFiles()
        guard lost.isEmpty else { throw StoreError.filesLost(lost) }
        return value
      }
    }
  }

  private func remembering<T: Sendable>(_ call: () async throws -> T) async throws -> T {
    do {
      return try await call()
    } catch {
      switch error {
      case let error as SQLiteError where error.isOfARefusedDatabase:
        await met.note(.damaged(error))
      case StoreError.filesLost(let files): await met.note(lost: files)
      default: break
      }
      throw error
    }
  }

  /// Nil where all is well. It asks the system for the three files at their paths, and SQLite for no row, no transaction and no
  /// lock. It waits only where each of the readers is in a read.
  func trouble() async -> DatabaseTrouble? {
    // In a task of its own: a caller that was cancelled is to be told what is so all the same, and not that it was cancelled
    switch await Task(operation: { try await database.lostFiles() }).result {
    case .success(let files) where files.isEmpty: return await met.first
    case .success(let files):
      await met.note(lost: files)
      return .lost(files)
    case .failure(let error): return .notKnown("\(error)")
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

/// The first trouble that does not end by itself, though a later look finds every file at its path. A file that was missing for
/// a time and is back is none: nothing else was opened in its place.
private actor TroubleMet {
  private(set) var first: DatabaseTrouble?

  func note(_ trouble: DatabaseTrouble) {
    if first == nil { first = trouble }
  }

  func note(lost files: [SQLiteLostFile]) {
    let lasting = files.filter { $0.loss != .missing }
    if !lasting.isEmpty { note(.wasLost(lasting)) }
  }
}
