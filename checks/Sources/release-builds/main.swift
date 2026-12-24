import Foundation

// Builds both apps in the Release configuration and refuses one that holds what only a UI test is to reach, or that
// is built without its server's host. Run from the repository's root, with the Xcode project and the derived data folder
// the Debug builds were made in.
let words = CommandLine.arguments.dropFirst()
guard words.count == 2, let project = words.first, let derivedData = words.last else {
  print(
    "release-builds takes the Xcode project and its derived data folder: one-gate.json gives both")
  exit(2)
}
do {
  for (scheme, destination) in [
    ("Notes-macOS", "platform=macOS"), ("Notes-iOS", "generic/platform=iOS Simulator"),
  ] {
    try refuseAWrongRelease(
      of: scheme, destination: destination,
      xcodebuild: ["xcodebuild", "-project", project, "-derivedDataPath", derivedData])
    print(
      "\(scheme): its Release build names its server and holds nothing that is for UI tests alone")
  }
} catch {
  print("error: \(error)")
  exit(1)
}
