import Foundation
import ProcessRunner

/// A text of each thing in app/Notes that only a UI test is to reach: its flags (UITestHooks.swift), the password set up
/// for it (UITestPasswordSetUp.swift) and the fake server (FakeServerAPI.swift). Swift keeps a literal of 15 bytes or
/// fewer in the code and not as text in the file, so each is to stand in a literal longer than that.
private let uiTestTexts = [
  "-uitest-", "no password was set up for the UI test", "fake-server-changes-served",
]

/// Builds the app of `scheme` in the Release configuration, and refuses one that holds a text of `uiTestTexts`.
/// `xcodebuild` is xcodebuild with the project and the folder it builds in, where the gate's checks have made the Debug
/// build.
func refuseUITestCodeInARelease(
  of scheme: String, destination: String, xcodebuild: [String]
) throws {
  let words = xcodebuild + ["-scheme", scheme, "-destination", destination, "-configuration"]
  try refuseABlindLook(atDebugApp: builtApp(words + ["Debug"]))
  let (end, output) = try attempt(words + ["Release", "ARCHS=arm64", "build"])
  guard end == .exited(0) else {
    throw Refused(
      "\(output)\nthe Release build of \(scheme) ended with \(end): mend each error above")
  }
  try refuseUITestCode(inReleaseApp: builtApp(words + ["Release"]))
}

/// Refuses a Debug build in which a text is not found: the look for it in a Release build would then show nothing.
func refuseABlindLook(atDebugApp app: String) throws {
  for text in uiTestTexts where try files(of: app, holding: text).isEmpty {
    throw Refused(
      "no file of the Debug build \(app) holds \"\(text)\", so that the Release build holds none shows nothing: give "
        + "uiTestTexts in checks/Sources/release-builds/ReleaseBuild.swift a text the app's UI test code has now, in a "
        + "literal of 16 bytes or longer")
  }
}

func refuseUITestCode(inReleaseApp app: String) throws {
  for text in uiTestTexts {
    let found = try files(of: app, holding: text)
    guard found.isEmpty else {
      throw Refused(
        "the Release build \(app) holds \"\(text)\", which is for UI tests alone, in "
          + "\(found.joined(separator: " ")): put the code it stands in under #if DEBUG, and leave DEBUG to the Debug "
          + "configuration in app/project.yml")
    }
  }
}

/// Where `xcodebuild`, given `words`, builds the app.
private func builtApp(_ words: [String]) throws -> String {
  struct Target: Decodable { let buildSettings: [String: String] }
  let answered = try answer(words + ["-showBuildSettings", "-json"])
  let targets = try JSONDecoder().decode([Target].self, from: Data(answered.utf8))
  guard
    let app = targets.map(\.buildSettings).first(where: { $0["WRAPPER_EXTENSION"] == "app" }),
    let folder = app["TARGET_BUILD_DIR"], let name = app["WRAPPER_NAME"]
  else {
    throw Refused("xcodebuild names no app among what it builds: \(words.joined(separator: " "))")
  }
  return "\(folder)/\(name)"
}

/// The files under `app` with `text` in them, each by its path in it, less those of a test bundle a build for testing
/// put in the app: the tests name what they test.
private func files(of app: String, holding text: String) throws -> [String] {
  guard FileManager.default.fileExists(atPath: app) else {
    throw Refused("there is no app at \(app): run `onegate test`, whose checks build it")
  }
  return try FileManager.default.subpathsOfDirectory(atPath: app).sorted().filter { path in
    let file = URL(filePath: "\(app)/\(path)")
    guard !path.contains(".xctest/"),
      try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
    else {
      return false
    }
    return try Data(contentsOf: file, options: .mappedIfSafe).range(of: Data(text.utf8)) != nil
  }
}
