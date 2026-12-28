import Foundation
import NotesStore
import OneSQLite
import ServerTestSupport
import Testing

/// Rows that contradict themselves: what no put writes, and what a hand that mends the database could.
@Test(arguments: [
  ("a living note with no blob", "1", "0", "NULL"),
  ("a deleted note with a blob", "1", "1", "x'41'"),
  ("a note that is neither living nor deleted", "1", "2", "NULL"),
  ("an empty blob", "1", "0", "x''"),
  ("a save number of 0", "0", "0", "x'41'"),
  ("a save number below 0", "-1", "1", "NULL"),
])
func aRowThatContradictsItselfIsRefusedByTheDatabase(
  what: String, saveNumber: String, deleted: String, blob: String
) async throws {
  for insert in [
    "INSERT INTO notes VALUES ('a', \(saveNumber), '{}', 1, \(deleted), \(blob), 1)",
    "INSERT INTO revisions VALUES ('a', \(saveNumber), \(deleted), \(blob), 1)",
  ] {
    let refusal = try await refusal(of: insert)
    guard case .constraint(let failure)? = refusal else {
      Issue.record(
        "\(what), by \(insert): \(refusal.map { "\($0)" } ?? "it was taken"), and a refusal by a CHECK was wanted"
      )
      continue
    }
    #expect(failure.message.hasPrefix("CHECK constraint failed"), "\(what), by \(insert)")
  }
}

/// A value of another type than its column's: SQLite puts a text above each number, so a CHECK alone would take one for a
/// number that is high enough, and the row would be read for no device.
@Test(arguments: [
  "INSERT INTO notes VALUES (x'61', 1, '{}', 1, 0, x'41', 1)",
  "INSERT INTO notes VALUES (NULL, 1, '{}', 1, 0, x'41', 1)",
  "INSERT INTO notes VALUES ('a', 'many', '{}', 1, 0, x'41', 1)",
  "INSERT INTO notes VALUES ('a', 1, x'7B7D', 1, 0, x'41', 1)",
  "INSERT INTO notes VALUES ('a', 1, '{}', 'last', 0, x'41', 1)",
  "INSERT INTO notes VALUES ('a', 1, '{}', 1.5, 0, x'41', 1)",
  "INSERT INTO notes VALUES ('a', 1, '{}', 1, 0, 'a text', 1)",
  "INSERT INTO notes VALUES ('a', 1, '{}', 1, 0, x'41', 'now')",
  "INSERT INTO revisions VALUES (x'61', 1, 0, x'41', 1)",
  "INSERT INTO revisions VALUES ('a', 'many', 0, x'41', 1)",
  "INSERT INTO revisions VALUES ('a', 1, 0, 'a text', 1)",
  "INSERT INTO revisions VALUES ('a', 1, 0, x'41', 'now')",
  "INSERT INTO keyring VALUES (1, 'first', x'41')",
  "INSERT INTO keyring VALUES (1, 1, 'a text')",
])
func aValueOfAnotherTypeThanItsColumnsIsRefusedByTheDatabase(insert: String) async throws {
  let refusal = try await refusal(of: insert)
  guard case .constraint? = refusal else {
    Issue.record(
      "\(insert): \(refusal.map { "\($0)" } ?? "it was taken"), and a refusal by a constraint was wanted"
    )
    return
  }
}

@Test(arguments: [
  ("a version of 0", "0", "x'41'"),
  ("a version below 0", "-1", "x'41'"),
  ("an empty blob", "1", "x''"),
])
func aKeyringThatNoPutWritesIsRefusedByTheDatabase(what: String, version: String, blob: String)
  async throws
{
  let insert = "INSERT INTO keyring VALUES (1, \(version), \(blob))"
  let refusal = try await refusal(of: insert)
  guard case .constraint(let failure)? = refusal else {
    Issue.record(
      "\(what), by \(insert): \(refusal.map { "\($0)" } ?? "it was taken"), and a refusal by a CHECK was wanted"
    )
    return
  }
  #expect(failure.message.hasPrefix("CHECK constraint failed"), "\(what), by \(insert)")
}

@Test func aKeyringOfTheFirstVersionWithItsBlobIsTaken() async throws {
  #expect(try await refusal(of: "INSERT INTO keyring VALUES (1, 1, x'41')") == nil)
}

@Test(arguments: [("0", "x'41'"), ("1", "NULL")])
func aLivingRowWithItsBlobAndADeletedOneWithNoneAreTaken(deleted: String, blob: String)
  async throws
{
  #expect(
    try await refusal(of: "INSERT INTO notes VALUES ('a', 1, '{}', 1, \(deleted), \(blob), 1)")
      == nil)
  #expect(
    try await refusal(of: "INSERT INTO revisions VALUES ('a', 1, \(deleted), \(blob), 1)") == nil)
}

/// What SQLite says to `insert` on a new database of the store's, nil where it is taken.
private func refusal(of insert: String) async throws -> SQLiteError? {
  var refusal: SQLiteError?
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let database = try SQLiteDatabase(path: path, file: .mustExist)
    do {
      try await database.write { tx in _ = try tx.execute(SQL(trusted: insert)) }
    } catch let error as SQLiteError {
      refusal = error
    } catch {
      await closeAndSeeItClosed(database)
      throw error
    }
    await closeAndSeeItClosed(database)
  }
  return refusal
}
