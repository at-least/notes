import Foundation
import OneGate
import Testing

@testable import NotesGate

@Suite struct PartsTests {
  @Test func theGateHoldsEveryTestStep() {
    let held = parts.map { part in "\(part.name): \(part.tests.map(\.name).joined(separator: " "))"
    }
    #expect(held == ["rules: ", "server: tests", "app: core ios-unit ios-ui"])
  }

  @Test func aPartRunsItsChecksAndEachOfItsTestSteps() {
    let planted = PartOfTheGate(
      name: "part", system: nil,
      checks: { (steps) throws(PartStopped) in try steps.check("first") {} },
      tests: [
        TestStep(name: "planted", reads: ["a"]) { _ in throw Refused("the planted fault") },
        TestStep(name: "beside", reads: ["a"]) { $0.say("beside ran") },
      ])
    let refusal = #expect(throws: Refused.self) {
      try withRecordedPass(of: [planted.part]) { _ in }
    }
    let said = refusal?.description ?? ""
    #expect(said.contains("first passed"))
    #expect(said.contains("the planted fault"))
    #expect(said.contains("beside ran"))
  }

  @Test func aStepReadsTheFileThatWritesIt() {
    let files = parts.flatMap { $0.tests }.map { URL(filePath: $0.file).lastPathComponent }
    #expect(files == ["Parts.swift", "AppPart.swift", "AppPart.swift", "AppPart.swift"])
  }

  @Test func aPassIsRecordedForTheFilesThatPassedAlone() throws {
    try withRecordedPass(of: parts.map { Part($0.name) { _ in } }) { folder in
      #expect(try whyNotPassed(repository: folder, runsEveryPart: true) == nil)
      try run(["sh", "-c", "echo changed > a"], in: folder)
      #expect(
        try whyNotPassed(repository: folder, runsEveryPart: true)?.contains("gate test --all")
          == true)
    }
  }

  @Test func aSystemThatLeavesTheAppOutRecordsNoPassOfTheWholeGate() throws {
    let why = try withRecordedPass(of: parts.map { Part($0.name) { _ in } }) {
      try whyNotPassed(repository: $0, runsEveryPart: false)
    }
    #expect(why?.contains("leaves the app part to macOS") == true)
  }
}

@Suite struct SimulatorTestsTests {
  private let passed = """
    Test Case '-[NotesUITests_iOS.NotesUITests testA]' passed (4.1 seconds).
    Test Case '-[NotesUITests_iOS.NotesUITests testB]' passed (2.0 seconds).
    """

  @Test func aRunThatPassedItsTestsIsTaken() {
    #expect(uiTestsPassed(passed) == 2)
    #expect(simulatorTestsRefusal(end: .exited(0), output: passed, passed: 2) == nil)
  }

  @Test func aRunStartedAgainAfterACrashIsRefused() {
    let output = passed + "\nRestarting after unexpected exit, crash, or test timeout\n"
    let refusal = simulatorTestsRefusal(end: .exited(0), output: output, passed: 2)
    #expect(refusal?.contains("crashed") == true)
  }

  @Test func aRunsLogHoldsNothingOfTheRunBefore() throws {
    let outputs = try inFolder { folder in
      try ["first", "second"].map { word in
        try logged(["sh", "-c", "echo \(word); echo \(word) >&2"], to: "\(folder)/logs/run.log")
          .output
      }
    }
    #expect(outputs == ["first\nfirst\n", "second\nsecond\n"])
  }

  @Test func aRunOfNoTestIsRefused() {
    #expect(
      simulatorTestsRefusal(end: .exited(0), output: "", passed: 0)?.contains("no test") == true)
  }

  @Test func aFailedRunIsRefusedWithWhatFailed() {
    let log = String(
      repeating:
        "2026-12-16 01:49:52.946965+0800 Notes_iOS[1:2] [boringssl] handshake Error: 4:error:10000438:SSL routines\n",
      count: 100)
    let output =
      log + "NotesUITests.swift:9: error: -[NotesUITests testA] : no row\n" + passed + "\n" + log
    let refusal = simulatorTestsRefusal(end: .exited(65), output: output, passed: 2)
    #expect(refusal?.contains("no row") == true)
    #expect(refusal?.contains("65") == true)
  }
}
