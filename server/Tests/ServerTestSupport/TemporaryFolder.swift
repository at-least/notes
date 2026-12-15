public import Foundation
public import NotesStore
import Testing

/// Runs `test` with a folder of its own, removed once `test` returns or throws. What `test` opened in the folder is
/// closed by then: a file written while the folder is being removed could stay behind.
public func withTemporaryFolder(_ test: (URL) async throws -> Void) async throws {
  let folder = FileManager.default.temporaryDirectory
    .appendingPathComponent("notes-server-test-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer {
    do {
      try FileManager.default.removeItem(at: folder)
    } catch {
      Issue.record("the test's temporary folder \(folder.path) was not removed: \(error)")
    }
  }
  try await test(folder)
}

/// Runs `test` over a store on the database at `path`, closed once `test` returns or throws.
public func withStore(at path: String, _ test: (Store) async throws -> Void) async throws {
  let store = try await Store(path: path)
  do {
    try await test(store)
  } catch {
    await store.close()
    throw error
  }
  await store.close()
}
