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
    "two rows of the stand-in for the server hold one seq",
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

  @Test func aReleaseBuildIsRemovedOnceItWasLookedAtRefusedOrNot() throws {
    for isRefused in [false, true] {
      try inFolder { folder in
        let path = "\(folder)/Notes.app"
        try app(in: path, holding: ["Notes"])
        var looked = false
        func look() throws {
          try removing(app: path) { app in
            looked = FileManager.default.fileExists(atPath: "\(app)/\(Self.program)")
            if isRefused { throw Refused("refused") }
          }
        }
        if isRefused { #expect(throws: Refused.self) { try look() } } else { try look() }
        #expect(looked, "it was gone before the look")
        #expect(!FileManager.default.fileExists(atPath: path), "refused: \(isRefused)")
      }
    }
  }

  /// The app is gone by the removal, which so fails.
  @Test(arguments: [false, true])
  func aReleaseAppThatCannotBeRemovedIsARefusalBesideTheLooksOwn(isRefused: Bool) throws {
    try inFolder { folder in
      let path = "\(folder)/Notes.app"
      try app(in: path, holding: ["Notes"])
      let refusal = try #require(throws: Refused.self) {
        try removing(app: path) { app in
          try FileManager.default.removeItem(atPath: app)
          if isRefused { throw Refused("the look's refusal") }
        }
      }
      #expect("\(refusal)".contains("was not removed"))
      #expect("\(refusal)".contains("the look's refusal") == isRefused)
    }
  }

  /// An app's Info.plist, as macOS or iOS keeps it, with `host` as its server's.
  private func plist(in folder: String, at path: String, host: String?) throws {
    let file = URL(filePath: "\(folder)/\(path)")
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let values = host.map { ["NotesServerHost": $0] } ?? ["CFBundleName": "Notes"]
    try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0).write(
      to: file)
  }

  @Test(arguments: ["Contents/Info.plist", "Info.plist"])
  func aReleaseBuildWhoseInfoPlistLacksTheHostItWasGivenIsRefused(path: String) throws {
    for host in [nil, "", "another.example.com"] {
      try inFolder { folder in
        try plist(in: folder, at: path, host: host)
        #expect(throws: Refused.self, "\(host ?? "none")") {
          try refuseAnotherServer(than: "notes.example.com", inReleaseApp: folder)
        }
      }
    }
    try inFolder { folder in
      try plist(in: folder, at: path, host: "notes.example.com")
      try refuseAnotherServer(than: "notes.example.com", inReleaseApp: folder)
    }
  }

  @Test func anIPhoneReleaseBuildWhoseInfoPlistLacksALaunchScreenIsRefused() throws {
    try inFolder { folder in
      try plist(in: folder, at: "Info.plist", host: "notes.example.com")
      let refusal = #expect(throws: Refused.self) {
        try refuseNoLaunchScreen(inReleaseApp: folder)
      }
      #expect(refusal?.description.contains("UILaunchScreen: {}") == true)
    }
    try inFolder { folder in
      try PropertyListSerialization.data(
        fromPropertyList: ["UILaunchScreen": [String: String]()], format: .binary, options: 0
      ).write(to: URL(filePath: "\(folder)/Info.plist"))
      try refuseNoLaunchScreen(inReleaseApp: folder)
    }
  }

  @Test func aReleaseBuildThatGoesThroughWithNoServerOrDoesNotSayWhatToWriteIsRefused() throws {
    let words = """
      error: the build setting NOTES_SERVER_HOST is empty, and Release takes it from a file: write there the line \
      NOTES_SERVER_HOST = <the host alone, with no https://>
      """
    for (end, output) in [(End.exited(0), words), (.exited(65), "error: no such module")] {
      #expect(throws: Refused.self, "\(end)") {
        try refuseABuildWithNoServer(of: "Notes-macOS", ended: end, saying: output)
      }
    }
    try refuseABuildWithNoServer(of: "Notes-macOS", ended: .exited(65), saying: words)
  }
}
