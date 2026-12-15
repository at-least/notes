public import Foundation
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
