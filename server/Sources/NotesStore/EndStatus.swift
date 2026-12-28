import OneSQLite

/// The exit status of a program that ended for its database: it was refused at the start, it is damaged or not what the program
/// left, or its files were lost under the program. The next start would meet the same, or by then another file at the path, and could lose rows that can
/// still be saved, so systemd is told not to start the unit again after it (PLAN.md, "2. Deploy").
public let statusOfARefusedDatabase: Int32 = 90

/// The exit status of a program that serves a database and ended in `error`: `statusOfARefusedDatabase`, or 1 for all that may
/// have passed by the next start, as a full disk, a lock that is held or an address that is taken.
///
/// It is the one place that decides which is which. Of an error of OneSQLite's that library says it, by `openAgain`: a disk that is
/// full or a right that is lacking is 1 too, as a start costs no row then and the server is back once that is mended.
public func exitStatus(of error: any Error) -> Int32 {
  let isOfTheDatabase =
    switch error {
    case let error as StoreError: error.isOfARefusedDatabase
    case let error as SQLiteError: error.openAgain == .notBeforeTheSteps
    default: false
    }
  return isOfTheDatabase ? statusOfARefusedDatabase : 1
}

extension StoreError {
  fileprivate var isOfARefusedDatabase: Bool {
    switch self {
    case .noDatabase, .nothingInDatabase, .schemaWithoutStamp, .formNotRead, .notWritten,
      .notRead, .notToBeEnded, .leftOpen:
      true
    // `notNew` is of the making of a database, and of no start
    case .emptyBlob, .nothingToPutBack, .otherEpoch, .noNextNumber, .notNew: false
    }
  }
}
