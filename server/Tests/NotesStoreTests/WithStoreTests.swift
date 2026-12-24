import Foundation
import NotesStore
import ServerTestSupport
import Testing

/// A store left open keeps the last saves in the `-wal`, outside the database's one file.
@Test(arguments: [false, true])
func aStoreIsClosedOnceWhatItWasOpenedForReturnsOrThrows(throwing: Bool) async throws {
  struct Thrown: Error {}
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    do {
      try await withStore(path: path, newOneBy: newOneByCommand, log: silentLog) { _ in
        #expect(FileManager.default.fileExists(atPath: path + "-wal"))
        if throwing { throw Thrown() }
      }
      #expect(!throwing, "what was thrown was lost")
    } catch is Thrown {}
    #expect(!FileManager.default.fileExists(atPath: path + "-wal"), "the store was left open")
  }
}
