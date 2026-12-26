public import Foundation
public import Logging
public import NotesStore
import Testing

/// Runs `test` with a folder of its own, removed once `test` returns or throws. What `test` opened in the folder is
/// closed by then: a file written while the folder is being removed could stay behind.
///
/// The folder is given by its path with no link in it, as OneSQLite names a file that was lost by its real path, and on macOS
/// a link leads to every temporary folder. A test of a path that goes through a link makes that link itself.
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
  try await test(URL(fileURLWithPath: try pathWithNoLink(to: folder), isDirectory: true))
}

/// The path of `folder`, which is there, with no link in it. Foundation's `resolvingSymlinksInPath` is not it: it takes the
/// `/private` off that macOS's temporary folder really lies in.
private func pathWithNoLink(to folder: URL) throws -> String {
  let real = unsafe realpath(folder.path, nil)
  defer { unsafe free(real) }
  return unsafe String(cString: try #require(real, "realpath gave no path for \(folder.path)"))
}

/// Every file of `folder`, by its name, with its bytes.
public func files(in folder: URL) throws -> [String: Data] {
  try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    .reduce(into: [:]) { $0[$1.lastPathComponent] = try Data(contentsOf: $1) }
}

/// The command that a refusal of the tests' own stores names.
public let newOneByCommand = "make-one-for-the-test"

/// Runs `test` over a store on the database at `path`, closed once `test` returns or throws. What the store logs as it
/// opens goes to `log`, and nowhere where none is given.
public func withStore(
  at path: String, log: Logger = silentLog, _ test: (Store) async throws -> Void
) async throws {
  try await withStore(path: path, newOneBy: newOneByCommand, log: log, test)
}

/// The same over a new database, made at `path`, where no file is.
public func withStore(
  onANewDatabaseAt path: String, _ test: (Store) async throws -> Void
) async throws {
  try await makeNewDatabase(at: path, log: silentLog)
  try await withStore(at: path, test)
}

/// A log whose lines go nowhere.
public let silentLog = Logger(label: "test", factory: { _ in SwiftLogNoOpLogHandler() })
