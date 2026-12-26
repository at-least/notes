import Foundation
import NotesStore
import OneSQLite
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

/// Whatever the run over the store came to: what is thrown has the program end without a close, and says the run's own error too.
@Test(arguments: [false, true])
func aStoreWhoseFileWasLostIsNotClosedOnceWhatItWasOpenedForReturnsOrThrows(throwing: Bool)
  async throws
{
  struct Thrown: Error {}
  try await withTemporaryFolder { folder in
    let database = folder.appendingPathComponent("notes.db")
    let moved = folder.appendingPathComponent("moved.db")
    try await makeNewDatabase(at: database.path, log: silentLog)
    var left: [String: Data] = [:]
    let error = await #expect(throws: StoreError.self) {
      try await withStore(path: database.path, newOneBy: newOneByCommand, log: silentLog) { store in
        let epoch = Epoch.make()
        _ = try await store.putKeyring(
          base: 0, blob: Data("k".utf8), actedOn: epoch, epoch: epoch)
        try FileManager.default.moveItem(at: database, to: moved)
        try FileManager.default.copyItem(at: moved, to: database)
        left = try files(in: folder)
        if throwing { throw Thrown() }
      }
    }
    guard case .leftOpen(.lost(let files), let failure)? = error else {
      Issue.record("it ended in \(String(describing: error))")
      return
    }
    #expect(files.map(\.loss) == [.replaced])
    #expect(failure == (throwing ? "Thrown()" : nil))
    let said = error.map { "\($0)" } ?? ""
    #expect(said.hasPrefix("\(files[0]). "), "\(said)")
    #expect(said.hasSuffix(". The run itself ended in: Thrown()") == throwing, "\(said)")
    #expect(exitStatus(of: try #require(error)) == 90)
    #expect(try ServerTestSupport.files(in: folder) == left)
  }
}
