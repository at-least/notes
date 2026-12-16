import Foundation
import OneGate

/// Runs a program with what it prints in the file `log`, so that a long run can be read while it runs and after it.
/// `meanwhile` is given what the file holds so far, every `pause` seconds while the program runs.
func logged(
  _ words: [String], to log: String, stoppingAfter bound: Int = 2 * programBound,
  pause: Double = 5, meanwhile: (String) throws -> Void = { _ in }
) throws -> (end: End, output: String) {
  let file = URL(filePath: log)
  try FileManager.default.createDirectory(
    at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
  let limit = ContinuousClock.now + .seconds(bound)
  var running = try Running(words, output: log, errors: log)
  while true {
    switch try running.wait(upTo: pause) {
    case .ended(let end):
      return (end, try String(contentsOfFile: log, encoding: .utf8))
    case .running(let still):
      guard ContinuousClock.now < limit else {
        // given up, which ends it with every process of its group before its output is read
        _ = consume still
        return (.stopped(after: bound), try String(contentsOfFile: log, encoding: .utf8))
      }
      // read as bytes: the last line may be half written
      try meanwhile(String(decoding: try Data(contentsOf: file), as: UTF8.self))
      running = still
    }
  }
}

/// The stacks of an app whose main thread stands still under a UI test, each taken while it still stands, as XCTest
/// itself keeps none: in one run on GitHub's Mac a lock sheet's opening stood until its test was ended, 265 s later, and
/// nothing told where (2026-12-16). They change no run's end.
struct StuckAppStacks {
  /// The files' path but for `<n>.log`: beside the run's own log and, like it, ending in `.log`, so GitHub keeps them
  /// with a failed run.
  private let prefix: String
  /// Writes the app's stacks to the file named.
  private let take: (_ file: String) throws -> Void
  private var lines = 0

  /// `log` is the run's own. The stacks of the run before are removed, as they would be read as this one's.
  init(log: String, take: @escaping (_ file: String) throws -> Void) throws {
    let log = URL(filePath: log)
    let folder = log.deletingLastPathComponent()
    let name = "\(log.deletingPathExtension().lastPathComponent)-stuck-"
    prefix = folder.appending(path: name).path
    self.take = take
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    for old in try FileManager.default.contentsOfDirectory(atPath: folder.path)
    where old.hasPrefix(name) {
      try FileManager.default.removeItem(at: folder.appending(path: old))
    }
  }

  /// Takes the stacks once for each line that tells of a main thread that stands still and that no output given before
  /// held, and answers a sentence for each: the file they are in, or why they were not taken.
  mutating func takeStacks(forNewLinesIn output: String) throws -> [String] {
    let told = output.split(separator: "\n").filter { $0.contains(standsStill) }
    return try told.dropFirst(lines).map { line in
      lines += 1
      let file = "\(prefix)\(lines).log"
      do {
        try take(file)
        return "the app's main thread stands still, its stacks are in \(file): \(line)"
      } catch {
        // a gate asked to end ends here too, and starts no other program
        try refuseIfInterrupted()
        return
          "the app's main thread stands still and its stacks were not taken (\(error)): \(line)"
      }
    }
  }
}

/// What XCTest says once the main run loop did not come to rest for a minute after an event, and then it goes on with the
/// app. Its failure, "process main thread busy for 30.0s", is told as the app is ended, too late for a stack; an
/// animation that never ends has a sentence of its own, and the main thread is free under it.
private let standsStill = "App event loop idle notification not received"

/// Samples the app `name` of the simulator for 5 s.
func sampleApp(_ name: String, on simulator: String, to file: String) throws {
  let app = try process(ofApp: name, on: simulator)
  _ = try answer(["sample", app, "5", "-file", file], stoppingAfter: 60)
}

/// The id of the app's process. A simulator's app is a process of the Mac's own, and the path of its program holds the
/// simulator's id, so another simulator's is never taken for it.
func process(ofApp name: String, on simulator: String) throws -> String {
  let program = "/\(simulator)/data/Containers/Bundle/Application/[^/]+/\(name).app/\(name)"
  let (end, found) = try attempt(["pgrep", "-f", program], stoppingAfter: 60)
  guard end == .exited(0), let first = found.split(separator: "\n").first else {
    // pgrep's 1 is that it found none
    let why = end == .exited(1) ? "no program runs there" : "pgrep ended with \(end): \(found)"
    throw Refused("the app at \(program) has no process to sample: \(why)")
  }
  return String(first)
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
