public import Foundation
public import NotesSync
import Synchronization
public import Testing

/// The folder of one test: every file a test writes is in it, and it is removed once the test ends, passed, failed or
/// thrown out of. `.temporaryFolder` on the test, or on its suite for each of the suite's tests, makes it.
///
/// This file is also compiled into the app's unit tests (`app/project.yml`), which link no NotesSyncTestSupport.
public final class TemporaryFolder: Sendable {
  @TaskLocal fileprivate static var current: TemporaryFolder?

  public let url: URL
  private let openedStores = Mutex<[LocalStore]>([])

  fileprivate init() throws {
    url = FileManager.default.temporaryDirectory
      .appendingPathComponent("notes-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  public static func ofThisTest() throws -> TemporaryFolder {
    guard let current else { throw NoTemporaryFolder() }
    return current
  }

  fileprivate func closeAtTheTestsEnd(_ store: LocalStore) {
    openedStores.withLock { $0.append(store) }
  }

  /// The stores are closed first: one still open could write a file into the folder while it is being removed.
  fileprivate func closeStoresAndRemove() async {
    for store in openedStores.withLock({ $0 }) { await store.close() }
    do {
      try FileManager.default.removeItem(at: url)
    } catch {
      Issue.record("the test's temporary folder \(url.path) was not removed: \(error)")
    }
  }
}

struct NoTemporaryFolder: Error, CustomStringConvertible {
  let description =
    "this test has no temporary folder: write @Test(.temporaryFolder), or @Suite(.temporaryFolder) for each test of a suite"
}

public struct TemporaryFolderTrait: TestTrait, SuiteTrait, TestScoping {
  public var isRecursive: Bool { true }

  public func provideScope(
    for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
  ) async throws {
    let folder = try TemporaryFolder()
    do {
      try await TemporaryFolder.$current.withValue(folder) { try await function() }
    } catch {
      await folder.closeStoresAndRemove()
      throw error
    }
    await folder.closeStoresAndRemove()
  }
}

extension Trait where Self == TemporaryFolderTrait {
  /// Gives the test a folder of its own (`TemporaryFolder.ofThisTest()`), removed once the test ends.
  public static var temporaryFolder: Self { Self() }
}

/// A path for a store file in the test's temporary folder, another one each call.
public func tempStoreURL(_ name: String) throws -> URL {
  try TemporaryFolder.ofThisTest().url
    .appendingPathComponent("\(name)-\(UUID().uuidString).sqlite3")
}

/// Opens the store at `path`, closed once the test ends, before its temporary folder is removed.
public func openStore(at path: URL) async throws -> LocalStore {
  let folder = try TemporaryFolder.ofThisTest()
  let store = try await LocalStore.open(path: path)
  folder.closeAtTheTestsEnd(store)
  return store
}
