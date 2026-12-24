import Foundation

/// The repository's root, in whose folder server/Tests/AcceptanceTests this file is.
let repository = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { place, _ in
  place.deletingLastPathComponent()
}

/// The release build of `notes` to test in place of the debug build beside the tests, by its path from the repository's root:
/// the gate's step release-tests names it (one-gate.json).
let releaseBuild = ProcessInfo.processInfo.environment["NOTES_PROGRAM"].map {
  repository.appendingPathComponent($0)
}
