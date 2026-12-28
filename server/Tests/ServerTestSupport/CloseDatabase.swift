public import OneSQLite
public import Testing

/// Closes a database that the test opened by itself, and fails the test where it stays open. The one way of the tests to close
/// one, but for a test that loses or damages the files: that one gives them up, by `closeGivingUpLostFiles()`.
public func closeAndSeeItClosed(
  _ database: SQLiteDatabase, sourceLocation: SourceLocation = #_sourceLocation
) async {
  let answer = await database.close()
  guard answer != .closed else { return }
  Issue.record(
    "close() left the test's own database open: \(answer), wanted .closed",
    sourceLocation: sourceLocation)
}
