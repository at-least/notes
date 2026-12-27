import OneSQLite
import Testing

/// Closes a database that the test opened by itself, beside the store or in its place, and fails the test where it stays open.
func closeAndSeeItClosed(
  _ database: SQLiteDatabase, sourceLocation: SourceLocation = #_sourceLocation
) async {
  let answer = await database.close()
  guard answer != .closed else { return }
  Issue.record("the database stayed open: \(answer)", sourceLocation: sourceLocation)
}
