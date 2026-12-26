import OneSQLite

/// The exit status of a program that ended for its database: it was refused at the start, it is damaged, or its files were lost
/// under the program. The next start would meet the same, or by then another file at the path, and could lose rows that can
/// still be saved, so systemd is told not to start the unit again after it (PLAN.md, "2. Deploy").
public let statusOfARefusedDatabase: Int32 = 90

/// The exit status of a program that serves a database and ended in `error`: `statusOfARefusedDatabase`, or 1 for all that may
/// have passed by the next start, as a full disk, a lock that is held or an address that is taken.
///
/// It is the one place that decides which is which. An error that the two switches below do not name does not compile until it
/// is decided. What they cannot hold is a new code of SQLite's inside a `SQLiteFailure`: that is 1 until `isOfADamagedFile`
/// names it.
public func exitStatus(of error: any Error) -> Int32 {
  let isOfTheDatabase =
    switch error {
    case let error as StoreError: error.isOfARefusedDatabase
    case let error as SQLiteError: error.isOfARefusedDatabase
    default: false
    }
  return isOfTheDatabase ? statusOfARefusedDatabase : 1
}

extension StoreError {
  fileprivate var isOfARefusedDatabase: Bool {
    switch self {
    case .noDatabase, .nothingInDatabase, .schemaWithoutStamp, .formNotRead, .notWritten,
      .notToBeEnded, .leftOpen:
      true
    // `notNew` is of the making of a database, and of no start
    case .emptyBlob, .nothingToPutBack, .otherEpoch, .noNextNumber, .notNew: false
    }
  }
}

extension SQLiteError {
  /// Of an open, that it refused the database itself, and of any other call, that it failed as by a damaged file.
  var isOfARefusedDatabase: Bool {
    switch self {
    case .noFile, .emptyFile, .logWithoutDatabase: true
    case .cannotOpen(_, _, let failure), .failed(let failure), .cannotWriteCopy(_, let failure),
      .busy(let failure), .constraint(let failure):
      failure.filesChangedDuringTheOpen || failure.isOfADamagedFile
    case .noStatement, .severalStatements, .transactionControl, .connectionSetting, .nulInSQL,
      .notANumber, .handParameter, .valueNotAParameter, .valueOrdersNothing, .listTakenForOneValue,
      .wrongCall, .writeInRead, .severalRows, .noRow, .noValue, .writeOfWhatIsRead, .notOneColumn,
      .nothingInserted, .notAnInsert, .insertWithoutRowid, .notUTF8, .noSuchColumn,
      .ambiguousColumn, .mismatch, .dateOutOfRange, .transactionEnded, .closed, .timedOut,
      .rolledBack, .foreignKeyViolations, .fileExists:
      false
    }
  }
}

extension SQLiteFailure {
  /// 522 is SQLite's code for a file or a log that is shorter than it has to be, as where something deleted, emptied or cut it
  /// (OneSQLite's README, "Watch the files of an open database").
  fileprivate var isOfADamagedFile: Bool { isNotADatabase || isCorrupt || extendedCode == 522 }
}
