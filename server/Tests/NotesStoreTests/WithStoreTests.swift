import Foundation
import Logging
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
      #expect(
        !throwing, "withStore returned where its body threw Thrown(), wanted that error thrown")
    } catch is Thrown {}
    #expect(
      !FileManager.default.fileExists(atPath: path + "-wal"),
      "the log is there after withStore ended, wanted the store closed and its log gone")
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
      Issue.record(
        "withStore, whose file was replaced by a copy in its body, ended in \(error.map { "\($0)" } ?? "no StoreError"), wanted StoreError.leftOpen with .lost and the run's own error"
      )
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

/// Nobody saves and nobody asks while another file is in the place: the store's own look, each second, is all that can meet it.
/// The line of the log is waited for, and without the look none comes.
@Test(.timeLimit(.minutes(1)))
func aFileThatWasReplacedAndPutBackBetweenTwoSavesIsNoticed() async throws {
  try await withTemporaryFolder { folder in
    let path = folder.appendingPathComponent("notes.db").path
    let away = folder.appendingPathComponent("away.db").path
    try await makeNewDatabase(at: path, log: silentLog)
    let lines = KeptLines()
    let error = await #expect(throws: StoreError.self) {
      try await withStore(path: path, newOneBy: newOneByCommand, log: lines.logger(from: .error)) {
        store in
        try FileManager.default.moveItem(atPath: path, toPath: away)
        try FileManager.default.copyItem(atPath: away, toPath: path)
        var said: [String] = []
        while said.isEmpty {
          try await Task.sleep(for: .milliseconds(20))
          said = lines.take()
        }
        #expect(
          said[0].hasPrefix("watch the database's files: another file is at `\(path)`, "),
          "\(said)")
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.moveItem(atPath: away, toPath: path)
        let epoch = Epoch.make()
        let saved = try? await store.putKeyring(
          base: 0, blob: Data("k".utf8), actedOn: epoch, epoch: epoch)
        #expect(
          saved == nil, "putKeyring after a file was replaced and put back, wanted it refused")
      }
    }
    guard case .leftOpen(.wasLost(let files), runEndedIn: nil)? = error else {
      Issue.record(
        "withStore, whose file was replaced and put back in its body, ended in \(error.map { "\($0)" } ?? "no StoreError"), wanted StoreError.leftOpen with .wasLost and no error of the run"
      )
      return
    }
    #expect(files.map(\.loss) == [.replaced])
  }
}
