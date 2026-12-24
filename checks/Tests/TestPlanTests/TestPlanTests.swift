import Foundation
import ProcessRunner
import Testing

@testable import test_plan

@Suite struct TestPlanTests {
  /// `sdks` are those of the target More, a unit-test bundle that no plan here names: none, where it is not to be there.
  private static func project(more sdks: [String]) -> String {
    let more =
      sdks.isEmpty
      ? ""
      : #"E5 = { isa = PBXNativeTarget; name = More; productType = "\#(unitTests)"; buildConfigurationList = L5; };"#
    let configurations = sdks.enumerated().map { index, sdk in
      "M\(index) = { isa = XCBuildConfiguration; buildSettings = { \(sdk) }; };"
    }
    return """
      // !$*UTF8*$!
      {
        objects = {
          A1 /* App */ = { isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application"; };
          B2 = { isa = PBXNativeTarget; name = Units; productType = "\(unitTests)"; };
          C3 = { isa = PBXNativeTarget; name = Screens; productType = "com.apple.product-type.bundle.ui-testing"; };
          D4 = { isa = PBXGroup; name = Units; };
          \(more)
          L5 = { isa = XCConfigurationList; buildConfigurations = (\(sdks.indices.map { "M\($0)" }.joined(separator: ", "))); };
          \(configurations.joined(separator: "\n    "))
        };
      }
      """
  }
  private static let unitTests = "com.apple.product-type.bundle.unit-test"

  private static func scheme(plans: [String], testables: String = "") -> String {
    let references = plans.map {
      #"<TestPlanReference reference = "container:\#($0)"></TestPlanReference>"#
    }
    return """
      <?xml version="1.0" encoding="UTF-8"?>
      <Scheme version = "1.7">
        <TestAction buildConfiguration = "Debug">
          <TestPlans>\(references.joined())</TestPlans>
          <Testables>\(testables)</Testables>
        </TestAction>
      </Scheme>
      """
  }

  private static let units = entry("B2", "Units")
  private static let screens = entry("C3", "Screens", #""parallelizable" : false,"#)

  private static func entry(_ identifier: String, _ name: String, _ keys: String = "") -> String {
    #"{ \#(keys) "target" : { "identifier" : "\#(identifier)", "name" : "\#(name)" } }"#
  }

  private static func configuration(_ name: String, _ options: String = "") -> String {
    #"{ "id" : "\#(name)", "name" : "\#(name)", "options" : { \#(options) } }"#
  }

  /// What the check says of a plan with `entries`, nil where it takes the plan. With no `scheme` there is no such file.
  private func refusal(
    of entries: [String] = [screens, units], app: String = "A1", options: String = "",
    configured: String = "", configurations: String? = nil,
    project made: String = project(more: []),
    scheme: String? = scheme(plans: ["Notes.xctestplan"])
  ) throws -> String? {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let project = folder.appending(path: "Notes.xcodeproj")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data(made.utf8).write(to: project.appending(path: "project.pbxproj"))
    let schemeFile = folder.appending(path: "Notes-iOS.xcscheme")
    try scheme.map { try Data($0.utf8).write(to: schemeFile) }
    let plan = folder.appending(path: "Notes.xctestplan")
    let text = """
      {
        "configurations" : [ \(configurations ?? Self.configuration("Only", configured)) ],
        "defaultOptions" : { \(options) "targetForVariableExpansion" : { "identifier" : "\(app)", "name" : "App" } },
        "testTargets" : [ \(entries.joined(separator: ", ")) ]
      }
      """
    try Data(text.utf8).write(to: plan)
    do {
      _ = try refuseAWrongPlan(plan.path, project: project.path, scheme: schemeFile.path)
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

  @Test func aTestTargetOfIOSThatThePlanDoesNotNameIsRefusedWithTheEntryToWrite() throws {
    let made = Self.project(more: ["SDKROOT = iphoneos;", "SDKROOT = iphoneos;"])
    let said = try #require(try refusal(project: made))
    #expect(said.contains("does not name More, a test target of iOS"), "\(said)")
    #expect(said.contains(#""identifier" : "E5", "name" : "More""#), "\(said)")
  }

  @Test func aTestTargetOfMacOSIsNoneOfThePlans() throws {
    let made = Self.project(more: ["SDKROOT = macosx;", "SDKROOT = macosx;"])
    #expect(try refusal(project: made) == nil)
  }

  @Test(arguments: [["", ""], ["SDKROOT = iphoneos;", "SDKROOT = macosx;"], ["SDKROOT = auto;"]])
  func aTestTargetLeftOutWhosePlatformCannotBeToldIsRefused(sdks: [String]) throws {
    let said = try #require(try refusal(project: Self.project(more: sdks)))
    #expect(said.contains("cannot be told"), "\(said)")
    #expect(said.contains("Write platform: iOS or platform: macOS"), "\(said)")
  }

  @Test(arguments: ["retryOnFailure", "untilFailure", "fixedIterations"])
  func aPlanThatRepeatsATestIsRefused(mode: String) throws {
    let key = #""testRepetitionMode" : "\#(mode)""#
    let byDefault = try #require(try refusal(options: key + ","))
    #expect(byDefault.contains(#"remove the keys "testRepetitionMode""#), "\(byDefault)")
    #expect(byDefault.contains("from defaultOptions"), "\(byDefault)")
    let configured = try #require(try refusal(configured: key))
    #expect(configured.contains(#"the options of the configuration "Only""#), "\(configured)")
  }

  @Test func aPlanWithAnotherNumberOfConfigurationsThanOneIsRefused() throws {
    let two = "\(Self.configuration("Once")), \(Self.configuration("Again"))"
    let said = try #require(try refusal(configurations: two))
    #expect(said.contains(#"has 2 configurations, "Once" and "Again","#), "\(said)")
    #expect(said.contains("leave one of them"), "\(said)")
    let ofNone = try #require(try refusal(configurations: ""))
    #expect(ofNone.contains("has no configuration, where one was looked for"), "\(ofNone)")
  }

  @Test(arguments: [[], ["Other.xctestplan"], ["Notes.xctestplan", "Other.xctestplan"]])
  func aSchemeThatRunsAnythingButThePlanIsRefused(plans: [String]) throws {
    let said = try #require(try refusal(scheme: Self.scheme(plans: plans)))
    #expect(said.contains("where Notes.xctestplan alone was looked for"), "\(said)")
    #expect(said.contains("testPlans: [{ path: Notes.xctestplan, defaultPlan: true }]"), "\(said)")
    #expect(!said.contains("targets:"), "\(said)")
  }

  private static let testable = """
    <TestableReference skipped = "NO"><BuildableReference BlueprintName = "Units"></BuildableReference></TestableReference>
    """

  @Test func aSchemeWithATestTargetBesideThePlanIsRefused() throws {
    let made = Self.scheme(plans: ["Notes.xctestplan"], testables: Self.testable)
    let said = try #require(try refusal(scheme: made))
    #expect(said.contains("Notes.xctestplan and the test targets Units,"), "\(said)")
    #expect(said.contains("take targets: out"), "\(said)")
    #expect(!said.contains("write testPlans:"), "\(said)")
  }

  @Test func aSchemeWithTestTargetsInThePlansPlaceIsToldToTakeThemOutAndToWriteThePlan() throws {
    let said = try #require(try refusal(scheme: Self.scheme(plans: [], testables: Self.testable)))
    #expect(said.contains("runs no test plan and the test targets Units,"), "\(said)")
    #expect(
      said.contains("write testPlans: [{ path: Notes.xctestplan, defaultPlan: true }]"), "\(said)")
    #expect(said.contains("take targets: out"), "\(said)")
  }

  @Test(arguments: [nil, "no scheme"])
  func aSchemeThatIsNotThereOrIsNoneIsRefused(scheme: String?) throws {
    let said = try #require(try refusal(scheme: scheme))
    #expect(said.contains("cannot be read as a scheme"), "\(said)")
    #expect(said.contains("Run `cd app && xcodegen generate`"), "\(said)")
  }
}
