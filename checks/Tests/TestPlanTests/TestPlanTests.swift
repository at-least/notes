import Foundation
import ProcessRunner
import Testing

@testable import test_plan

@Suite struct TestPlanTests {
  private static let project = """
    // !$*UTF8*$!
    {
      objects = {
        A1 /* App */ = { isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application"; };
        B2 = { isa = PBXNativeTarget; name = Units; productType = "com.apple.product-type.bundle.unit-test"; };
        C3 = { isa = PBXNativeTarget; name = Screens; productType = "com.apple.product-type.bundle.ui-testing"; };
        D4 = { isa = PBXGroup; name = Units; };
      };
    }
    """
  private static let units = entry("B2", "Units")
  private static let screens = entry("C3", "Screens", #""parallelizable" : false,"#)

  private static func entry(_ identifier: String, _ name: String, _ keys: String = "") -> String {
    #"{ \#(keys) "target" : { "identifier" : "\#(identifier)", "name" : "\#(name)" } }"#
  }

  /// What the check says of a plan with `entries`, nil where it takes the plan.
  private func refusal(of entries: [String], app: String = "A1") throws -> String? {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let project = folder.appending(path: "Notes.xcodeproj")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data(Self.project.utf8).write(to: project.appending(path: "project.pbxproj"))
    let plan = folder.appending(path: "Notes.xctestplan")
    let app =
      #""defaultOptions" : { "targetForVariableExpansion" : { "identifier" : "\#(app)", "name" : "App" } }"#
    try Data("{ \(app), \"testTargets\" : [\(entries.joined(separator: ", "))] }".utf8)
      .write(to: plan)
    do {
      _ = try refuseAWrongPlan(plan.path, project: project.path)
      return nil
    } catch let refused as Refused {
      return "\(refused)"
    }
  }

  @Test func aPlanWithNoKeyForTheUnitTestsAndFalseForTheUITestsIsTaken() throws {
    #expect(try refusal(of: [Self.screens, Self.units]) == nil)
  }

  @Test(arguments: ["true", "false"])
  func aPlanThatSaysWhetherTheUnitTestsRunBesideEachOtherIsRefused(value: String) throws {
    let units = Self.entry("B2", "Units", "\"parallelizable\" : \(value),")
    let said = try #require(try refusal(of: [Self.screens, units]))
    #expect(said.contains(#"gives Units the key "parallelizable""#))
    #expect(said.contains("remove the key"))
  }

  @Test(arguments: ["", #""parallelizable" : true,"#])
  func aPlanThatLetsTheUITestsRunBesideEachOtherIsRefused(keys: String) throws {
    let said = try #require(
      try refusal(of: [Self.entry("C3", "Screens", keys), Self.units]))
    #expect(said.contains(#"write "parallelizable" : false"#))
  }

  @Test func aStaleIdentifierIsRefusedWithTheOneToWrite() throws {
    for stale in ["FF", "C3", "D4"] {
      let said = try #require(
        try refusal(of: [Self.screens, Self.entry(stale, "Units")]), "\(stale)")
      #expect(said.contains(#"write "identifier" : "B2""#), "\(said)")
    }
    let said = try #require(try refusal(of: [Self.screens, Self.units], app: "FF"))
    #expect(said.contains(#"write "identifier" : "A1""#), "\(said)")
  }

  @Test func aTargetTheProjectDoesNotHaveIsRefused() throws {
    let said = try #require(try refusal(of: [Self.screens, Self.units, Self.entry("B2", "Gone")]))
    #expect(said.contains("name one of App Screens Units"), "\(said)")
  }

  @Test(arguments: [
    #""enabled" : false,"#, #""skippedTests" : ["A"],"#, #""selectedTests" : ["A"],"#,
    #""skippedTags" : {},"#, #""selectedTags" : {},"#,
  ])
  func aPlanThatSwitchesATestOffIsRefused(keys: String) throws {
    let said = try #require(try refusal(of: [Self.screens, Self.entry("B2", "Units", keys)]))
    #expect(said.contains("switches tests of Units off"))
  }

  @Test func aPlanWithoutOneOfTheTwoKindsIsRefused() throws {
    #expect(try refusal(of: [Self.screens])?.contains("names no unit test target") == true)
    #expect(try refusal(of: [Self.units])?.contains("names no UI test target") == true)
  }
}
