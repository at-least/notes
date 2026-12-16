import Foundation
import OneGate
import Testing

@testable import NotesGate

@Suite struct PartsTests {
  @Test func theGateHoldsEveryTestStep() {
    let held = parts.map { part in "\(part.name): \(part.tests.map(\.name).joined(separator: " "))"
    }
    #expect(held == ["rules: ", "server: tests", "app: core release-builds ios-unit ios-ui"])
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
    #expect(files == ["Parts.swift"] + Array(repeating: "AppPart.swift", count: 4))
  }
}

@Suite struct ReleaseBuildTests {
  private static let program = "Contents/MacOS/Notes"
  private let uiTestTexts = [
    "-uitest-temp-store", "no password was set up for the UI test", "fake-server-changes-served",
  ]

  /// An app's folder whose `file` holds `texts` between bytes that are no text.
  private func app(in folder: String, holding texts: [String], in file: String = program) throws {
    let path = URL(filePath: "\(folder)/\(file)")
    try FileManager.default.createDirectory(
      at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([0xff, 0xfe] + Array(texts.joined(separator: "\0").utf8) + [0]).write(to: path)
  }

  @Test func aReleaseBuildWithAnyTextOfAUITestIsRefused() throws {
    for text in uiTestTexts {
      try inFolder { folder in
        try app(in: folder, holding: ["Notes", text])
        let refusal = #expect(throws: Refused.self) { try refuseUITestCode(inReleaseApp: folder) }
        #expect(refusal?.description.contains(Self.program) == true, "\(text)")
      }
    }
    try inFolder { folder in
      try app(in: folder, holding: ["Notes"])
      try refuseUITestCode(inReleaseApp: folder)
    }
  }

  @Test func aDebugBuildThatLacksATextOfAUITestIsRefused() throws {
    for text in uiTestTexts {
      try inFolder { folder in
        try app(in: folder, holding: uiTestTexts.filter { $0 != text })
        // a build for testing has the tests' bundle in the app, and they name the flags
        try app(in: folder, holding: uiTestTexts, in: "PlugIns/NotesTests_iOS.xctest/NotesTests")
        #expect(throws: Refused.self, "\(text)") { try refuseABlindLook(atDebugApp: folder) }
      }
    }
    try inFolder { folder in
      try app(in: folder, holding: uiTestTexts)
      try refuseABlindLook(atDebugApp: folder)
    }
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

  @Test func aRunSaysItsSlowestTestsAndTheWaitsForAnAnimationItGaveUp() {
    let output =
      (1...6).map {
        "Test Case '-[UI.UITests test\($0)]' \($0 == 6 ? "failed" : "passed") (\($0).2 seconds).\n"
      }
      .joined()
      + "    t =    74.18s App animations complete notification not received, will attempt to continue.\n"
    #expect(
      whereTheTimeWent(output)
        == "; the slowest: test6 6s, test5 5s, test4 4s, test3 3s, test2 2s; waits of a minute for an animation given up: 1"
    )
    #expect(whereTheTimeWent("\u{2714} Test run with 245 tests in 6 suites passed") == "")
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

  private static let stuck =
    "    t =   117.55s         App event loop idle notification not received, will attempt to continue.\n"

  @Test func anAppThatStandsStillHasItsStacksTakenOnceForEachLineThatTellsIt() throws {
    var files: [String] = []
    var stacks = try StuckAppStacks(log: "/no-such-folder/notes-ios-ui.log") { files.append($0) }
    #expect(try stacks.takeStacks(forNewLinesIn: passed).isEmpty)
    let said = try stacks.takeStacks(forNewLinesIn: Self.stuck)
    #expect(said.count == 1)
    #expect(said.first?.contains("/no-such-folder/notes-ios-ui-stuck-1.log") == true)
    #expect(try stacks.takeStacks(forNewLinesIn: Self.stuck + passed).isEmpty)
    #expect(
      try stacks.takeStacks(forNewLinesIn: Self.stuck + passed + "\n" + Self.stuck).count == 1)
    #expect(files.map { $0.suffix(11) } == ["stuck-1.log", "stuck-2.log"])
  }

  @Test func anAppThatIsNotStuckOrHasEndedGetsNoStacksTaken() throws {
    let others = """
          t =    74.18s App animations complete notification not received, will attempt to continue.
      NotesUITests.swift:9: error: testA : Unable to perform work on main run loop, process main thread busy for 30.0s
      """
    var stacks = try StuckAppStacks(log: "/no-such-folder/run.log") { _ in }
    #expect(try stacks.takeStacks(forNewLinesIn: others).isEmpty)
  }

  @Test func stacksThatCannotBeTakenAreSaidAndTheRunGoesOn() throws {
    var stacks = try StuckAppStacks(log: "/no-such-folder/run.log") { _ in
      throw Refused("the planted refusal")
    }
    let said = try stacks.takeStacks(forNewLinesIn: Self.stuck)
    #expect(said.count == 1)
    #expect(said.first?.contains("the planted refusal") == true)
  }

  @Test func theStacksOfTheRunBeforeAreRemoved() throws {
    let left = try inFolder { folder in
      for name in ["a-ios-ui.log", "a-ios-ui-stuck-1.log", "b-ios-ui-stuck-1.log"] {
        try Data().write(to: URL(filePath: "\(folder)/\(name)"))
      }
      _ = try StuckAppStacks(log: "\(folder)/a-ios-ui.log") { _ in }
      return try FileManager.default.contentsOfDirectory(atPath: folder).sorted()
    }
    #expect(left == ["a-ios-ui.log", "b-ios-ui-stuck-1.log"])
  }

  @Test func theAppsProcessIsTheOneOfItsOwnSimulator() throws {
    try inFolder { folder in
      let app = "\(folder)/ONE/data/Containers/Bundle/Application/1-2/Notes_iOS.app"
      try FileManager.default.createDirectory(atPath: app, withIntermediateDirectories: true)
      try Data("echo up; sleep 60\n".utf8).write(to: URL(filePath: "\(app)/Notes_iOS"))
      // given up after a second, with the process looked for while it ran
      _ = try logged(
        ["sh", "\(app)/Notes_iOS"], to: "\(folder)/run.log", stoppingAfter: 1, pause: 0.1
      ) { output in
        guard output.contains("up") else { return }
        let own = try process(ofApp: "Notes_iOS", on: "ONE")
        #expect(Int(own) != nil)
        let refusal = #expect(throws: Refused.self) {
          try process(ofApp: "Notes_iOS", on: "ANOTHER")
        }
        #expect(refusal?.description.contains("no program runs there") == true)
      }
    }
  }

  @Test func aProgramPastItsBoundIsGivenUp() throws {
    let end = try inFolder { folder in
      try logged(["sleep", "60"], to: "\(folder)/run.log", stoppingAfter: 1, pause: 0.1).end
    }
    #expect(end == .stopped(after: 1))
  }

  @Test func aRunsLogIsReadWhileTheProgramStillRuns() throws {
    let seen = try inFolder { folder in
      // the program ends only once its first line was read: nothing read meanwhile, it ends with 1 after 30 s
      let wait = "for i in $(seq 300); do [ -f read ] && exit 0; sleep 0.1; done; exit 1"
      return try logged(
        ["sh", "-c", "cd '\(folder)' && echo first && \(wait)"], to: "\(folder)/run.log", pause: 0.1
      ) { output in
        if output.contains("first") {
          _ = FileManager.default.createFile(atPath: "\(folder)/read", contents: nil)
        }
      }
    }
    #expect(seen.end == .exited(0))
    #expect(seen.output == "first\n")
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
