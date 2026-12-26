import Foundation
import OneSQLite
import ServerTestSupport
import Testing

@testable import NotesStore

/// A `SQLiteDatabase` that nobody holds any more closes itself, on a thread of its own: a program that ends right after may be
/// gone before that or not, so its end does not show it. `watched` is all that holds the database here.
@Test(arguments: [false, true])
func aDatabaseThatIsNotToBeClosedIsNotLetGoOfEither(isLost: Bool) async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    func openAndClose() async throws -> (() -> Bool) {
      let database = try SQLiteDatabase(path: path, file: .mustExist)
      let watched = WatchedDatabase(database)
      if isLost { try FileManager.default.removeItem(atPath: path) }
      do {
        try await watched.close(after: nil)
        #expect(!isLost, "it was closed")
      } catch {
        #expect(isLost, "\(error)")
      }
      return { [weak database] in database != nil }
    }
    let isHeld = try await openAndClose()
    #expect(isHeld() == isLost)
  }
}
