import Foundation
public import OneGate

/// A test step of a part, held as a value so that the gate's own tests see which there are: an edit once took a step
/// out of the gate, which then passed while holding nothing of it (2026-12-13).
public struct TestStep: Sendable {
  public let name: String
  public let reads: [String]
  /// The file that writes the step, which OneGate counts among what it reads.
  let file: String
  let work: @Sendable (Steps) throws -> Void

  init(
    name: String, reads: [String], writtenIn file: String = #filePath,
    work: @escaping @Sendable (Steps) throws -> Void
  ) {
    self.name = name
    self.reads = reads
    self.file = file
    self.work = work
  }
}

/// A part as its checks and its test steps, which `part` runs in that order.
public struct PartOfTheGate: Sendable {
  public let name: String
  /// The one system that runs it; nil for a part every system runs.
  let system: GateSystem?
  let checks: @Sendable (Steps) throws(PartStopped) -> Void
  public let tests: [TestStep]

  public var part: Part {
    Part(name, on: system) { (steps) throws(PartStopped) in
      try checks(steps)
      for test in tests {
        try steps.step(test.name, reads: test.reads, writtenIn: test.file) { try test.work(steps) }
      }
    }
  }
}

/// The parts of the gate, in their order: the app's is left to macOS, where Xcode is.
public let parts = [rulesPart, serverPart, appPart]

/// The rules of Rules.swift, over the app's files too, on every system: they read text alone.
let rulesPart = PartOfTheGate(
  name: "rules", system: nil,
  checks: { (steps) throws(PartStopped) in
    try steps.check("own-rules") { try refuseWhatBreaksARule(in: ".") }
  }, tests: [])

let serverPart = PartOfTheGate(
  name: "server", system: nil,
  checks: { (steps) throws(PartStopped) in
    try steps.check("build") { try buildWithTests("server") }
  },
  tests: [
    TestStep(name: "tests", reads: ["server"]) { steps in
      try packageTests(of: "server", steps)
    }
  ])

func buildWithTests(_ package: String) throws {
  try passing(
    ["swift", "build", "--build-tests"], in: package,
    fix: "\(package) does not build: mend each error above")
}

/// The tests of a package built already, refused unless every test target's run held as many as the compiler built.
func packageTests(of package: String, _ steps: Steps) throws {
  let counts = try swiftTests(package: package)
  let (end, output) = try attempt(["swift", "test", "--skip-build"], in: package)
  try refuseSwiftTestsOtherThan(counts, end: end, output: output)
  steps.say("\(swiftTestsPassedInAll(output)) tests ran, as swift test list lists them")
}
