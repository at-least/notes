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

struct TwoTemporaryFolders: Error, CustomStringConvertible {
  let description =
    "this test asks for a temporary folder twice, and would wait for a second place while it holds one: take .temporaryFolder off the test, whose suite has it"
}

/// The places of the tests that have a temporary folder: only so many of them run beside each other, as each opens stores
/// and a process may hold only so many files open. A test that waits for a place has begun nothing.
actor Places {
  /// An app in the iOS simulator may hold 2,560 files open, and the app's unit tests all at once asked for more. A store
  /// takes 11, for its five connections; the test that held most had 34 open at its end, and a statement on the store's
  /// file from outside it takes a store's more for as long as it runs (2026-12-24). So 24 tests take 1,080 at most, and a
  /// test that opens twice as many stores as any does now still fits.
  static let ofThisProcess = Places(24)

  private var free: Int
  private var waiting: [CheckedContinuation<Void, Never>] = []

  init(_ count: Int) { free = count }

  var waitingCount: Int { waiting.count }

  func take() async {
    if free > 0 {
      free -= 1
    } else {
      await withCheckedContinuation { waiting.append($0) }
    }
  }

  /// The place goes to the test that has waited longest.
  func giveBack() {
    if waiting.isEmpty {
      free += 1
    } else {
      waiting.removeFirst().resume()
    }
  }
}

public struct TemporaryFolderTrait: TestTrait, SuiteTrait, TestScoping {
  /// Those that every test of the process shares, but for a test of this trait.
  let places: Places

  public var isRecursive: Bool { true }

  public func provideScope(
    for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
  ) async throws {
    guard TemporaryFolder.current == nil else { throw TwoTemporaryFolders() }
    await places.take()
    do {
      try await runInAFolder(function)
    } catch {
      await places.giveBack()
      throw error
    }
    await places.giveBack()
  }

  private func runInAFolder(_ function: @Sendable () async throws -> Void) async throws {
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
  public static var temporaryFolder: Self { Self(places: .ofThisProcess) }
}

/// A path for a store file in the test's temporary folder, another one each call.
public func tempStoreURL(_ name: String) throws -> URL {
  try TemporaryFolder.ofThisTest().url
    .appendingPathComponent("\(name)-\(UUID().uuidString).sqlite3")
}

/// Opens the store at `path`, closed once the test ends, before its temporary folder is removed. A store that stays open then
/// fails the test: one that loses or damages the files gives them up before, by `store.database.closeGivingUpLostFiles()`.
public func openStore(at path: URL) async throws -> LocalStore {
  let folder = try TemporaryFolder.ofThisTest()
  let store = try await LocalStore.open(path: path)
  folder.atTheTestsEnd { await closeAndSeeItClosed(store) }
  return store
}

/// Closes `store`, and fails the test where it stays open.
public func closeAndSeeItClosed(
  _ store: LocalStore, sourceLocation: SourceLocation = #_sourceLocation
) async {
  if await store.close() { return }
  Issue.record(
    "the store stayed open: the log of the category store says why", sourceLocation: sourceLocation)
}

/// The files of the store at `path` that hold `text` ("" is the store's own, "-wal" its log), read as they stand: a
/// store still open has not emptied its log.
public func storeFiles(at path: URL, holding text: String) throws -> [String] {
  try storeFiles(at: path, holding: Data(text.utf8))
}

public func storeFiles(at path: URL, holding bytes: Data) throws -> [String] {
  try ["", "-wal", "-shm"].filter { suffix in
    let file = URL(fileURLWithPath: path.path + suffix)
    guard FileManager.default.fileExists(atPath: file.path) else { return false }
    return try Data(contentsOf: file).range(of: bytes) != nil
  }
}
