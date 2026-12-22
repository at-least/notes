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
  private let closes = Mutex<[@Sendable () async -> Void]>([])

  fileprivate init() throws {
    url = FileManager.default.temporaryDirectory
      .appendingPathComponent("notes-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  public static func ofThisTest() throws -> TemporaryFolder {
    guard let current else { throw NoTemporaryFolder() }
    return current
  }

  /// Has `close` run once the test ends, before the folder is removed: for whatever else could write a file into it.
  public func atTheTestsEnd(_ close: @escaping @Sendable () async -> Void) {
    closes.withLock { $0.append(close) }
  }

  /// What the test opened is closed first: a file written while the folder is being removed could stay behind.
  fileprivate func closeAllAndRemove() async {
    for close in closes.withLock({ $0 }) { await close() }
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

struct NotInAnExitTest: Error, CustomStringConvertible {
  let description =
    "openStoreInExitTest(at:) was called outside an exit test: write openStore(at:), which closes the store"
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
      await folder.closeAllAndRemove()
      throw error
    }
    await folder.closeAllAndRemove()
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
  folder.atTheTestsEnd { await store.close() }
  return store
}

/// The files of the store at `path` that hold `text` ("" is the store's own, "-wal" its log), read as they stand: a
/// store still open has not emptied its log.
public func storeFiles(at path: URL, holding text: String) throws -> [String] {
  try ["", "-wal", "-shm"].filter { suffix in
    let file = URL(fileURLWithPath: path.path + suffix)
    guard FileManager.default.fileExists(atPath: file.path) else { return false }
    return try Data(contentsOf: file).range(of: Data(text.utf8)) != nil
  }
}

/// Opens the store at `path` in the child process of an exit test, where no trait runs: the test makes the path with
/// `tempStoreURL` outside the exit test's body and captures it.
public func openStoreInExitTest(at path: URL) async throws -> LocalStore {
  guard TemporaryFolder.current == nil else { throw NotInAnExitTest() }
  return try await LocalStore.open(path: path)
}
