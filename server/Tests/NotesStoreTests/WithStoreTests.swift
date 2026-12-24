import Foundation
import Logging
import NotesStore
import ServerTestSupport
import Testing

/// A store left open keeps the last saves in the `-wal`, outside the database's one file.
@Test(arguments: [false, true])
func aStoreIsClosedOnceWhatItWasOpenedForReturnsOrThrows(throwing: Bool) async throws {
  struct Thrown: Error {}
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let log = Logger(label: "test", factory: { _ in SwiftLogNoOpLogHandler() })
    do {
      try await withStore(path: path, log: log) { _ in
        #expect(FileManager.default.fileExists(atPath: path + "-wal"))
        if throwing { throw Thrown() }
      }
      #expect(!throwing, "what was thrown was lost")
    } catch is Thrown {}
    #expect(!FileManager.default.fileExists(atPath: path + "-wal"), "the store was left open")
  }
}
