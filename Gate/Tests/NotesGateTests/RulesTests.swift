import Foundation
import OneGate
import Testing

@testable import NotesGate

/// A line that breaks a rule, in a file the rule reads.
struct Plant: Sendable, CustomTestStringConvertible {
  let rule: String
  let path: String
  let line: String
  var testDescription: String { "\(rule): \(line)" }
}

private let syncAcceptance = "app/NotesCore/Tests/NotesSyncAcceptanceTests/PlantTests.swift"
private let serverAcceptance = "server/Tests/AcceptanceTests/PlantTests.swift"
private let appUnit = "app/NotesTests/PlantTests.swift"
private let serverUnit = "server/Tests/NotesStoreTests/PlantTests.swift"
private let view = "app/Notes/PlantView.swift"

private let plants = onePlantEach + everyCallNamed

/// A plant for each name a rule's pattern lists.
private let everyCallNamed =
  ["putNote", "deleteNote", "putKeyring", "keyring", "changes"].map {
    Plant(
      rule: "server-acceptance-over-http", path: serverAcceptance, line: "try await store.\($0)(a)")
  }
  + ["select", "delete", "openNewNote", "undoDelete", "saveEdit"].map {
    Plant(rule: "acts-in-order", path: view, line: "Task { await model.\($0)(note) }")
  }
  + ["FileManager.default.url(for: .itemReplacementDirectory)", "mkdtemp(name)", "mkstemp(name)"]
  .flatMap {
    [
      Plant(rule: "app-test-files-are-removed", path: appUnit, line: $0),
      Plant(rule: "server-test-files-are-removed", path: serverUnit, line: $0),
    ]
  }
  + [
    "XCTAssertTrue(row.waitForExistence(timeout: 30))", "row.waitForNonExistence(timeout: 30)",
    "let gone = expectation(for: absent, evaluatedWith: row)",
    "let gone = XCTNSPredicateExpectation(", "app.wait(for: .runningForeground, timeout: 10)",
    "XCTWaiter.wait(for: [gone], timeout: 30)",
  ].map { Plant(rule: "look-before-waiting", path: "app/UITests/Plant.swift", line: $0) }

private let onePlantEach = [
  Plant(
    rule: "sync-acceptance-through-the-entry-points", path: syncAcceptance,
    line: "@testable import NotesSync"),
  Plant(
    rule: "server-acceptance-over-http", path: serverAcceptance, line: "@testable import NotesHTTP"),
  Plant(
    rule: "server-acceptance-over-http", path: serverAcceptance,
    line: "let store = try await Store(path: path)"),
  Plant(
    rule: "server-acceptance-over-http", path: serverAcceptance,
    line: "let database = try SQLiteDatabase(path: path)"),
  Plant(rule: "server-acceptance-over-http", path: serverAcceptance, line: "import OneDB"),
  Plant(
    rule: "one-sqlite", path: "app/NotesCore/Sources/NotesSync/Plant.swift", line: "import SQLite3"),
  Plant(rule: "one-sqlite", path: "app/UITests/Plant.swift", line: "import SQLite3"),
  Plant(
    rule: "app-test-files-are-removed", path: appUnit,
    line: "let folder = FileManager.default.temporaryDirectory"),
  Plant(
    rule: "app-test-files-are-removed", path: syncAcceptance,
    line: "let folder = NSTemporaryDirectory()"),
  Plant(
    rule: "app-test-files-are-removed", path: syncAcceptance,
    line: "let store = try await LocalStore.open(path: path)"),
  Plant(
    rule: "app-test-files-are-removed", path: syncAcceptance,
    line: "let store: LocalStore = try await .open(path: path)"),
  Plant(
    rule: "app-test-files-are-removed", path: syncAcceptance,
    line: "let store = try await LocalStore.open("),
  Plant(
    rule: "server-test-files-are-removed", path: serverUnit,
    line: "let folder = FileManager.default.temporaryDirectory"),
  Plant(
    rule: "server-test-stores-are-closed", path: serverUnit,
    line: "let store = try await Store(path: path)"),
  Plant(
    rule: "server-test-stores-are-closed", path: serverUnit, line: "let store = try await Store("),
  Plant(
    rule: "server-test-stores-are-closed", path: serverUnit,
    line: "let store = try await Store.init(path: path)"),
  Plant(
    rule: "server-test-stores-are-closed", path: serverUnit,
    line: "let store: Store = try await .init(path: path)"),
  Plant(rule: "acts-in-order", path: view, line: "Task { await model.delete(note) }"),
  Plant(
    rule: "launch-arguments-at-entry", path: view,
    line: "let arguments = ProcessInfo.processInfo.arguments"),
  Plant(
    rule: "real-server-at-entry", path: appUnit,
    line: #"let server = URL(string: "https://notes.example.com")"#),
  Plant(
    rule: "real-server-at-entry", path: "app/UITests/Plant.swift",
    line: #"let server = URL(string: "https://notes.example.com/healthz")"#),
  Plant(
    rule: "one-kdf-work-factor", path: view, line: "let key = derive(password, iterations: 1)"),
  Plant(
    rule: "one-kdf-work-factor", path: "app/NotesCore/Sources/NotesSync/Plant.swift",
    line: "let key = derive(password, iterations: 600_000)"),
  Plant(
    rule: "one-product-a-build", path: "scripts/plant.sh",
    line: "swift build -c release --product notes --product notes-rehearsal"),
]

/// Gives `work` a repository of the rules' folders and the files they leave out, with `files` in it.
private func withRepository<Result>(
  holding files: [String: String], _ work: (String) throws -> Result
) throws -> Result {
  try inFolder { folder in
    try run(["git", "init", "--quiet", folder])
    var all: [String: String] = [:]
    for rule in rules {
      for read in rule.folders {
        all[read.hasSuffix(".md") ? read : "\(read)/clean.txt"] = "clean\n"
      }
      // each holds what its rule refuses elsewhere
      for exception in rule.exceptions {
        all[exception, default: ""] +=
          plants.filter { $0.rule == rule.name }.map(\.line).joined(separator: "\n") + "\n"
      }
    }
    for (path, text) in all.merging(files, uniquingKeysWith: { _, given in given }) {
      let file = URL(filePath: "\(folder)/\(path)")
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: file)
    }
    return try work(folder)
  }
}

@Suite struct RulesTests {
  @Test(arguments: plants) func aPlantedFaultIsRefusedWithItsPlaceAndItsFix(_ plant: Plant) throws {
    let rule = try #require(rules.first { $0.name == plant.rule })
    let (found, refusal) = try withRepository(holding: [plant.path: "\n\(plant.line)\n"]) {
      folder in
      (
        try findings(of: rule, in: folder),
        #expect(throws: Refused.self) { try refuseWhatBreaksARule(in: folder) }
      )
    }
    #expect(found == ["\(plant.path):2: \(plant.line)"])
    let said = try #require(refusal).description
    #expect(said.contains("\(plant.path):2: \(plant.line)"))
    #expect(said.contains(rule.fix))
  }

  @Test func everyRuleHasAPlant() {
    #expect(Set(plants.map(\.rule)) == Set(rules.map(\.name)))
  }

  @Test func aCleanRepositoryPassesWithWhatTheLeftOutFilesHold() throws {
    try withRepository(holding: [:]) { try refuseWhatBreaksARule(in: $0) }
  }

  @Test func aSealedBoxOpenedOverTwoLinesIsNoStore() throws {
    try withRepository(holding: [appUnit: "let text = try AES.GCM.open(\n  box, using: key)\n"]) {
      try refuseWhatBreaksARule(in: $0)
    }
  }

  @Test func everyFaultIsNamedInOneRefusal() throws {
    let refusal = try withRepository(holding: [
      view: "Task { await model.delete(note) }\n", serverUnit: "Store(path: path)\n",
    ]) { folder in
      #expect(throws: Refused.self) { try refuseWhatBreaksARule(in: folder) }
    }
    let said = try #require(refusal).description
    #expect(said.contains("acts-in-order"))
    #expect(said.contains("server-test-stores-are-closed"))
  }

  @Test func aLeftOutFileThatMovedIsNamed() throws {
    let refusal = try withRepository(holding: [:]) { folder in
      try FileManager.default.removeItem(atPath: "\(folder)/app/Notes/AppModel.swift")
      return #expect(throws: Refused.self) { try refuseWhatBreaksARule(in: folder) }
    }
    #expect(
      try #require(refusal).description.contains("app/Notes/AppModel.swift, which is not there"))
  }
}
