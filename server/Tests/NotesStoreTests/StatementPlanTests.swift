import Foundation
import OneSQLite
import OneSQLiteTesting
import ServerTestSupport
import Testing

@testable import NotesStore

/// The lines of the plans that can be of a table read whole, each with the statements that have it. OneSQLite's README says
/// which lines those are, under "Ask a statement's plan".
private func wholeReads(in statements: [StatementThatRan]) throws -> [String: [String]] {
  var found: [String: [String]] = [:]
  for statement in statements {
    for line in try statement.plan {
      let isMinOrMax = line.hasPrefix("SEARCH ") && !line.contains(" USING ")
      if line.hasPrefix("SCAN ") || line.contains(" AUTOMATIC ") || isMinOrMax {
        found[line, default: []].append(statement.sql)
      }
    }
  }
  return found
}

/// All that a start and the requests ask of the store. What is new in `Store` is called here too.
@Test func noStatementOfTheStoreReadsAllOfATableButThoseThatAreTo() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let database = try SQLiteDatabase(path: path, file: .mustExist)
    do {
      let store = Store(database)
      let epoch = Epoch.make()
      let statements = try await statementsThatRan(on: database) {
        _ = try await store.whatItHolds(path: path, newOneBy: newOneByCommand)
        var base = SavedVersions.none
        for content in [NoteContent.living(Data("x".utf8)), .deleted] {
          let put = try await store.putNote(
            id: "a", base: base, sameAsBase: false, content: content, actedOn: epoch, epoch: epoch,
            now: 1)
          guard case .written(let versions) = put else {
            Issue.record(
              "putNote(base: \(base.json)) with the versions that the last put answered gave \(put), wanted .written"
            )
            return
          }
          base = versions
        }
        _ = try await store.changes(since: 0)
        for base in [Int64(0), 1] {
          _ = try await store.putKeyring(
            base: base, blob: Data("k".utf8), actedOn: epoch, epoch: epoch)
        }
        _ = try await store.keyring()
      }
      let read = try wholeReads(in: statements)
      let expected = [
        // Once at each start, for the line that says what was opened: no request asks it
        "SCAN notes": ["SELECT count(*) FROM notes WHERE deleted = 0"],
        // The table has one row at most
        "SCAN keyring": ["SELECT count(*) > 0 FROM keyring"],
        "SEARCH keyring": ["SELECT COALESCE(max(version), 0) FROM keyring"],
        // The largest key of the table itself, which is at its end: one row is read
        "SEARCH revisions": ["SELECT COALESCE(max(rowid), 0) FROM revisions"],
      ]
      #expect(
        read == expected,
        "a statement that reads all of a table is given an index, or is named here with why it is to"
      )
      await closeAndSeeItClosed(database)
    } catch {
      await closeAndSeeItClosed(database)
      throw error
    }
  }
}
