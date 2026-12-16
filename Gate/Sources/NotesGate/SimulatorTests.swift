import Foundation
import OneGate

/// Runs a program with what it prints in the file `log`, so that a long run can be read while it runs and after it.
func logged(_ words: [String], to log: String) throws -> (end: End, output: String) {
  let file = URL(filePath: log)
  try FileManager.default.createDirectory(
    at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
  let end = try Running(words, output: log, errors: log).wait(stoppingAfter: 2 * programBound)
  return (end, try String(contentsOfFile: log, encoding: .utf8))
}

/// Why a test run on the simulator did not pass; nil when it did. `passed` is how many tests its output says passed.
func simulatorTestsRefusal(end: End, output: String, passed: Int) -> String? {
  let lines = why(output, marks: failureMarks + [restarted, "Failing tests:", "TEST FAILED"])
  guard end == .exited(0) else { return "\(lines)\nxcodebuild test ended with \(end)" }
  // xcodebuild starts the bundle again after a crash, and those lines are the only place the crash is named: a run
  // started again is a failed one, whatever its tests then said
  guard !output.contains(restarted) else {
    return "\(lines)\na test process crashed and xcodebuild started it again: mend the crash"
  }
  guard passed > 0 else {
    return "\(lines)\nxcodebuild passed and ran no test: mend the test target the step names"
  }
  return nil
}

private let restarted = "Restarting after unexpected exit"

/// How many XCTest tests a run's output says passed.
func uiTestsPassed(_ output: String) -> Int {
  output.split(separator: "\n").count { $0.hasPrefix("Test Case '") && $0.contains("' passed (") }
}

/// The slowest XCTest tests of a run's output, and how often XCTest gave up its wait, of a minute, for an app that went
/// on animating: 12 of them, in testPreviewRendersMarkdown, made one UI run 12 minutes longer (2026-12-16). Empty for a
/// run without XCTest tests.
func whereTheTimeWent(_ output: String) -> String {
  let timed = output.matches(
    of: /(?m)^Test Case '-\[\S+ (\w+)\]' (?:passed|failed) \(([0-9.]+) seconds\)/
  ).compactMap { found in Double(found.2).map { (name: found.1, seconds: $0) } }
  guard !timed.isEmpty else { return "" }
  let slowest = timed.sorted { $0.seconds > $1.seconds }.prefix(5)
    .map { "\($0.name) \(Int($0.seconds.rounded()))s" }.joined(separator: ", ")
  let givenUp = output.split(separator: "\n").count {
    $0.contains("App animations complete notification not received")
  }
  return "; the slowest: \(slowest); waits of a minute for an animation given up: \(givenUp)"
}
