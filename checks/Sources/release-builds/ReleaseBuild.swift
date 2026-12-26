import Foundation
import ProcessRunner

/// A text of each thing in the app that only a UI test is to reach: its flags (UITestHooks.swift), the password set up
/// for it (UITestPasswordSetUp.swift), the fake server (FakeServerAPI.swift) and what it answers with (NotesCore's
/// ServerStandIn.swift). Swift keeps a literal of 15 bytes or fewer in the code and not as text in the file, so each is
/// to stand in a literal longer than that.
private let uiTestTexts = [
  "-uitest-", "no password was set up for the UI test", "fake-server-changes-served",
  "two rows of the stand-in for the server hold one seq",
]

/// Given to xcodebuild for the Release builds here: the real host is in a file of the user's machines
/// (app/server-host.sh), and the gate runs where that file is not. It stands nowhere else in the repository, so an app
/// that names it was given it here. The host of a Debug build (app/project.yml) would show nothing: written into the
/// Info.plist, where it hides whatever a build is given, it would look like the one given here.
private let serverHost = "given-by-release-builds.example.com"

/// Builds the app of `scheme` in the Release configuration, and refuses one that holds a text of `uiTestTexts` or lacks
/// the server's host or, where `isForIPhone`, a launch screen, and a build that goes through without a host.
/// `xcodebuild` is xcodebuild with the project and the folder it builds in, where the gate's checks have made the Debug
/// build.
func refuseAWrongRelease(
  of scheme: String, destination: String, isForIPhone: Bool, xcodebuild: [String]
) throws {
  let words = xcodebuild + ["-scheme", scheme, "-destination", destination, "-configuration"]
  try refuseABlindLook(atDebugApp: builtApp(words + ["Debug"]))
  let release = words + ["Release", "ARCHS=arm64"]
  let (end, output) = try attempt(release + ["NOTES_SERVER_HOST=\(serverHost)", "build"])
  guard end == .exited(0) else {
    throw Refused(
      "\(output)\nthe Release build of \(scheme) ended with \(end): mend each error above")
  }
  try removing(app: builtApp(words + ["Release"])) { app in
    try refuseUITestCode(inReleaseApp: app)
    try refuseAnotherServer(than: serverHost, inReleaseApp: app)
    if isForIPhone { try refuseNoLaunchScreen(inReleaseApp: app) }
  }
  // Given no word at all, as an empty one would hide a host that the project gives a Release build by itself
  let (endWithNone, outputWithNone) = try attempt(release + ["build"])
  try refuseABuildWithNoServer(of: scheme, ended: endWithNone, saying: outputWithNone)
}

/// Removes the app at `path` once `look` has ended, refused or not: a finished Release app that asks `serverHost` for its
/// notes is not to lie where a person can start it. One that cannot be removed is a refusal, beside `look`'s own.
func removing(app path: String, after look: (String) throws -> Void) throws {
  let looked = Result { try look(path) }
  do {
    try FileManager.default.removeItem(atPath: path)
  } catch {
    let left =
      "the Release build \(path), which asks \(serverHost), was not removed: \(error): remove it by hand: rm -r '\(path)'"
    if case .failure(let refusal) = looked { throw Refused("\(refusal)\n\(left)") }
    throw Refused(left)
  }
  print("removed the Release build \(path), which asks \(serverHost)")
  try looked.get()
}

/// Refuses an iPhone app with no launch screen: iOS then shows it in the frame of an older screen.
func refuseNoLaunchScreen(inReleaseApp app: String) throws {
  struct Info: Decodable {
    struct LaunchScreen: Decodable {}
    let launchScreen: LaunchScreen?
    enum CodingKeys: String, CodingKey { case launchScreen = "UILaunchScreen" }
  }
  let plist = "\(app)/Info.plist"
  let found = try PropertyListDecoder().decode(
    Info.self, from: Data(contentsOf: URL(filePath: plist))
  ).launchScreen
  guard found != nil else {
    throw Refused(
      "UILaunchScreen is missing in \(plist): write UILaunchScreen: {} among the info properties of the iOS app's "
        + "target in app/project.yml, whose info path is that target's own")
  }
}

/// Refuses an app whose Info.plist does not name `host`, which the build was given.
func refuseAnotherServer(than host: String, inReleaseApp app: String) throws {
  let plists = ["\(app)/Contents/Info.plist", "\(app)/Info.plist"]
  guard let plist = plists.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
    throw Refused("the Release build \(app) holds no Info.plist")
  }
  struct Info: Decodable {
    let serverHost: String?
    enum CodingKeys: String, CodingKey { case serverHost = "NotesServerHost" }
  }
  let found = try PropertyListDecoder().decode(
    Info.self, from: Data(contentsOf: URL(filePath: plist))
  ).serverHost
  guard found == host else {
    throw Refused(
      "NotesServerHost in \(plist) is \(found.map { "\"\($0)\"" } ?? "missing"), and the build was given \(host): "
        + "write NotesServerHost: $(NOTES_SERVER_HOST) among the info properties of the app's target in app/project.yml"
    )
  }
}

/// Refuses a Release build that was given no server's host and went through, or failed without the words to write.
func refuseABuildWithNoServer(of scheme: String, ended end: End, saying output: String) throws {
  let said = "NOTES_SERVER_HOST = <the host alone, with no https://>"
  guard end != .exited(0), output.contains("error: the build setting NOTES_SERVER_HOST is empty"),
    output.contains(said)
  else {
    throw Refused(
      "\(output)\nthe Release build of \(scheme) that was given no NOTES_SERVER_HOST ended with \(end), and is to fail "
        + "with the line to write: give both apps' targets the build phase of app/server-host.sh in app/project.yml, "
        + "and write NOTES_SERVER_HOST under its Debug configuration alone"
    )
  }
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
    throw Refused("there is no app at \(app): run `one-gate test`, whose checks build it")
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
