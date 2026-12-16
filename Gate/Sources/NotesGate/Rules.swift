import Foundation
import OneGate

/// A rule of this repository's own, held over the lines of its files: what OneGate's standard holds is not here.
public struct Rule: Sendable {
  public let name: String
  /// The files and folders it reads, from the repository's root.
  public let folders: [String]
  /// The files under `folders` it leaves out, each with why beside the rule.
  public let exceptions: Set<String>
  /// What no line may hold, as NSRegularExpression writes it; `$` is the line's end.
  public let pattern: String
  /// What is wrong, and what to write.
  public let fix: String
}

private let appTestSupport = "app/NotesCore/Tests/NotesSyncTestSupport/TemporaryFolder.swift"
private let serverTestSupport = "server/Tests/ServerTestSupport/TemporaryFolder.swift"
private let serverHarness = "server/Tests/AcceptanceTests/Support.swift"
private let uiTestWaits = "app/UITests/Waits.swift"
private let temporaryFile = "emporaryDirectory|itemReplacementDirectory|mkdtemp|mkstemp"

public let rules = [
  Rule(
    name: "sync-acceptance-through-the-entry-points",
    folders: ["app/NotesCore/Tests/NotesSyncAcceptanceTests"], exceptions: [],
    pattern: "@testable",
    fix:
      "a test of NotesSyncAcceptanceTests goes in and reads back through NotesSync's public names: import the module "
      + "plainly, or move a test of an internal name to app/NotesCore/Tests/NotesSyncTests"),
  // Support.swift, the harness, makes the store the server serves
  Rule(
    name: "server-acceptance-over-http",
    folders: ["server/Tests/AcceptanceTests"], exceptions: [serverHarness],
    pattern:
      #"@testable|Store\(path:|store\.(putNote|deleteNote|putKeyring|keyring|changes)\(|SQLiteDatabase\(|import OneDB"#,
    fix:
      "a test of AcceptanceTests reaches the server over HTTP alone: send the request through the Client withServer "
      + "gives, or move a test of the store to server/Tests/NotesStoreTests"),
  Rule(
    name: "one-sqlite",
    folders: ["app"], exceptions: [],
    pattern: "import SQLite3",
    fix: "the store's file is reached through OneDB alone, not the system's SQLite: import OneDB"),
  // The folders no test removed had come to 151,082 on the gate's simulator (2026-12-15). UITests, which is not read
  // here, makes and removes its own. An `.open(` after an M is AES.GCM's.
  Rule(
    name: "app-test-files-are-removed",
    folders: ["app/NotesTests", "app/NotesCore/Tests"], exceptions: [appTestSupport],
    pattern: temporaryFile + #"|(^|[^M])\.open\((path:|$)"#,
    fix:
      "the test makes a temporary file or opens a store that nothing removes or closes: write @Test(.temporaryFolder), "
      + "then tempStoreURL(_:) and openStore(at:), in an exit test openStoreInExitTest(at:) (\(appTestSupport))"
  ),
  Rule(
    name: "server-test-files-are-removed",
    folders: ["server/Tests"], exceptions: [serverTestSupport],
    pattern: temporaryFile,
    fix:
      "the test makes a temporary file that nothing removes: use withTemporaryFolder (\(serverTestSupport))"
  ),
  // Support.swift's store is closed by the server it is given to
  Rule(
    name: "server-test-stores-are-closed",
    folders: ["server/Tests"], exceptions: [serverTestSupport, serverHarness],
    pattern: #"(^|[^A-Za-z])Store(\.init)?\((path:|$)|\.init\(path:"#,
    fix: "the test opens a store that nothing closes: use withStore(at:) (\(serverTestSupport))"),
  // A Task of a view's own reaches the store in no set order (PLAN.md, Order)
  Rule(
    name: "acts-in-order",
    folders: ["app/Notes"], exceptions: ["app/Notes/AppModel.swift"],
    pattern: #"Task \{ await model\.(select|delete|openNewNote|undoDelete|saveEdit)\("#,
    fix:
      "a view starts a Task for an act: write model.act { await model.… }, or model.editTyped for an edit"
  ),
  Rule(
    name: "launch-arguments-at-entry",
    folders: ["app/Notes"], exceptions: ["app/Notes/NotesApp.swift"],
    pattern: "ProcessInfo",
    fix:
      "the launch arguments are read in app/Notes/NotesApp.swift alone: take the value as a parameter from there"
  ),
  // What a test could ask the real server through. That the app a test runs in does not is DebugLaunchTests'.
  Rule(
    name: "real-server-at-entry",
    folders: ["app"], exceptions: ["app/Notes/NotesApp.swift"],
    pattern: #"notes\.least\.at"#,
    fix:
      "the real server is named in app/Notes/NotesApp.swift alone, and no test asks it: use a stub, FakeServerAPI or "
      + "an address of notes.invalid"
  ),
  // XCTest's waits take their first look 1.02 to 1.10 s after they are called, where a look costs 0.013 s: 470 s of the
  // UI tests' 1,421 went so, for what was there already (the mini, 2026-12-16)
  Rule(
    name: "look-before-waiting",
    folders: ["app/UITests"], exceptions: [],
    pattern: #"waitFor(Non)?Existence|XCTWaiter|[Ee]xpectation\(|\bwait\(for:"#,
    fix:
      "the wait sleeps a second before its first look: write element.appears(within: 30), element.leaves(within: 30) "
      + "or, for anything else, comesTrue(within: 30) { … } (\(uiTestWaits))"),
  Rule(
    name: "one-kdf-work-factor",
    folders: ["app/Notes", "app/NotesCore/Sources"], exceptions: [],
    pattern: "iterations: [0-9]",
    fix:
      "a caller of the app pins a KDF work factor: leave the argument out, so NotesCrypto's own holds"
  ),
  // swift build takes one --product: given two on a line it builds the last alone (seen on lab, 2026-12-13: the
  // rehearsal binary was built, the deployed one was not)
  Rule(
    name: "one-product-a-build",
    folders: ["scripts", "server/Tests", "app/NotesCore/Tests"], exceptions: [],
    pattern: "swift build[^|;&]*--product[^|;&]*--product",
    fix:
      "a swift build names two products and builds the last alone: write one swift build for each product"
  ),
]

/// What breaks `rule` in `repository`, each as `path:line: the line`.
func findings(of rule: Rule, in repository: String) throws -> [String] {
  let pattern = try NSRegularExpression(pattern: rule.pattern)
  let read = try files(under: rule.folders, endingIn: "", repository: repository)
    .filter { !rule.exceptions.contains($0) }
  for exception in rule.exceptions
  where !FileManager.default.fileExists(atPath: "\(repository)/\(exception)") {
    throw Refused(
      "the rule \(rule.name) leaves out \(exception), which is not there: give it the path the file moved to, in "
        + "Gate/Sources/NotesGate/Rules.swift")
  }
  return try read.flatMap { path -> [String] in
    let data = try Data(contentsOf: URL(filePath: "\(repository)/\(path)"))
    // a picture of the app's is no text
    guard let text = String(data: data, encoding: .utf8) else { return [] }
    return text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap {
      number, line in
      let line = String(line)
      let whole = NSRange(line.startIndex..., in: line)
      guard pattern.firstMatch(in: line, range: whole) != nil else { return nil }
      return "\(path):\(number + 1): \(line.trimmingCharacters(in: .whitespaces))"
    }
  }
}

/// Refuses every line of `repository` that breaks a rule, all of them in one refusal.
public func refuseWhatBreaksARule(in repository: String) throws {
  let refusals = try rules.compactMap { rule -> String? in
    let found = try findings(of: rule, in: repository)
    guard !found.isEmpty else { return nil }
    return "\(found.joined(separator: "\n"))\n  \(rule.name): \(rule.fix)"
  }
  guard refusals.isEmpty else { throw Refused(refusals.joined(separator: "\n")) }
}
