import Foundation
import ProcessRunner
import Testing

@testable import release_builds

/// Gives `work` a folder of its own, removed after it.
private func inFolder(_ work: (String) throws -> Void) throws {
  let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: folder) }
  try work(folder.path)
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
