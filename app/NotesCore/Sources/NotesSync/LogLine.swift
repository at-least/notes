public import NotesLog
public import OneSQLite

extension SQLiteError: ErrorForTheLog {
  /// The package's words whole. They hold the SQL's text with a number in the place of each value, the names of tables and
  /// columns, a file's path, a rowid, a date that was to be stored and SQLite's own words, which name a constraint or a
  /// column; of a value that a column held they say the kind alone (`mismatch`, whose payload has the value itself). A new
  /// case of the package does not compile in `everyErrorOfTheDatabaseIsInALineWithNoValueOfARow`, which looks at each.
  public var lineInTheLog: LogLine { "\(wordsOf: self)" }
}

extension LogLine.Interpolation {
  fileprivate mutating func appendInterpolation(wordsOf error: SQLiteError) {
    append(words: error.description)
  }
}
