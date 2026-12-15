import Foundation
import OneGate

private let project = ["xcodebuild", "-project", "app/Notes.xcodeproj"]
private let uiTests = "NotesUITests_iOS"

/// What both iOS test steps build the app from.
private let appSources = [
  "app/project.yml", "app/Notes", "app/NotesCore/Package.swift", "app/NotesCore/Package.resolved",
  "app/NotesCore/Sources",
]

/// The scheme's tests are split in two steps, so a change of the unit tests alone does not run the UI tests' half
/// hour. The unit step runs what is not the UI tests', so a test target added to the scheme runs in it.
private let appTests = [
  TestStep(name: "core", reads: ["app/NotesCore"]) { steps in
    try packageTests(of: "app/NotesCore", steps)
  },
  TestStep(
    name: "ios-unit",
    reads: appSources + [
      "app/NotesTests", "app/NotesCore/Tests/NotesSyncTestSupport/TemporaryFolder.swift",
    ]
  ) { steps in
    try simulatorTests(
      ["-skip-testing:\(uiTests)"], log: "ios-unit", steps, count: swiftTestsPassedInAll)
  },
  TestStep(name: "ios-ui", reads: appSources + ["app/UITests"]) { steps in
    // a connected hardware keyboard hides the software keyboard, and the markdown toolbar sits on it
    try run([
      "defaults", "write", "com.apple.iphonesimulator", "ConnectHardwareKeyboard", "-bool",
      "false",
    ])
    try simulatorTests(
      ["-only-testing:\(uiTests)"], log: "ios-ui", steps, count: uiTestsPassed)
  },
]

/// The macOS UI tests stay out: on macOS 27.2 beta the launch attaches no window scene and the runner crashes
/// (Runner._applyScopingTraits).
let appPart = PartOfTheGate(
  name: "app", system: .macOS, checks: checkTheApp, tests: appTests)

@Sendable private func checkTheApp(_ steps: Steps) throws(PartStopped) {
  try steps.check("xcodebuild-is-the-wrapper") {
    guard try programOnPath("xcodebuild") != "/usr/bin/xcodebuild" else {
      throw Refused(
        "xcodebuild is /usr/bin's, which runs beside another project's macOS UI tests: put ~/bin, whose xcodebuild "
          + "waits for them, before /usr/bin on the PATH (dotfiles bin/xcodebuild)")
    }
  }
  try steps.check("xcodegen") {
    try passing(["xcodegen", "generate"], in: "app", fix: "mend app/project.yml")
  }
  try steps.check("core-build") { try buildWithTests("app/NotesCore") }
  try steps.check("macos-build") {
    try xcodebuild(["-scheme", "Notes-macOS", "-destination", "platform=macOS", "build"])
  }
  // the tests with it, so one that does not compile ends the gate here, before a simulator is made
  try steps.check("ios-build") {
    try xcodebuild([
      "-scheme", "Notes-iOS", "-destination", "generic/platform=iOS Simulator",
      "build-for-testing",
    ])
  }
}

private func xcodebuild(_ words: [String]) throws {
  try passing(project + words, fix: "the app does not build: mend each error above")
}

/// `count` reads how many tests passed from the run's output.
private func simulatorTests(
  _ chosen: [String], log: String, _ steps: Steps, count: (String) -> Int
) throws {
  let checkout = URL(filePath: FileManager.default.currentDirectoryPath).lastPathComponent
  let log = "\(NSHomeDirectory())/Library/Logs/notes/\(checkout)-\(log).log"
  try withSimulator("iPhone 17 Pro", iOS: .newest) { simulator in
    steps.say("what xcodebuild prints is in \(log), this run's alone")
    let (end, output) = try logged(
      project + ["-scheme", "Notes-iOS", "-destination", "id=\(simulator.udid)"] + chosen
        + ["test"], to: log)
    if let refusal = simulatorTestsRefusal(end: end, output: output, passed: count(output)) {
      throw Refused("\(refusal)\nthe whole output is in \(log)")
    }
    steps.say("\(count(output)) tests passed")
  }
}
