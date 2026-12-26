import Foundation

// Builds both apps in the Release configuration and refuses one that holds what only a UI test is to reach, that is
// built without its server's host, or that is the iPhone's and has no launch screen. Run from the repository's root,
// with the Xcode project and the derived data folder the Debug builds were made in.
let words = CommandLine.arguments.dropFirst()
guard words.count == 2, let project = words.first, let derivedData = words.last else {
  print(
    "release-builds takes the Xcode project and its derived data folder: one-gate.json gives both")
  exit(2)
}
do {
  for (scheme, destination, isForIPhone) in [
    ("Notes-macOS", "platform=macOS", false), ("Notes-iOS", "generic/platform=iOS Simulator", true),
  ] {
    try refuseAWrongRelease(
      of: scheme, destination: destination, isForIPhone: isForIPhone,
      xcodebuild: ["xcodebuild", "-project", project, "-derivedDataPath", derivedData])
    print(
      "\(scheme): its Release build names its server and holds nothing that is for UI tests alone"
        + (isForIPhone ? ", and has a launch screen" : ""))
  }
} catch {
  print("error: \(error)")
  exit(1)
}
