public import NotesLog
public import OneSQLite

// The errors of the store and the sync whose own words a line of the log quotes.

/// The SQL's text with a number in the place of each value, and of a value that was found its kind alone.
extension SQLiteError: ErrorForTheLog {}
/// A path, a note's id, numbers, and the first scalars of a row of `sync_state`, which holds epochs and numbers.
extension LocalStoreError: ErrorForTheLog {}
/// The id that was refused, which this app made or the server sent as one.
extension NoteIDNotLowercase: ErrorForTheLog {}
extension KeychainReadFailure: ErrorForTheLog {}
/// Ids, versions, dates and a `LogLine`.
extension SyncEnd: ErrorForTheLog {}
/// Ids, versions and numbers.
extension RuledOutAnswer: ErrorForTheLog {}
