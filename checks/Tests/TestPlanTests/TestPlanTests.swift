import Foundation
import ProcessRunner
import Testing

@testable import test_plan

@Suite struct TestPlanTests {
  /// `sdks` are those of the target More, a unit-test bundle that a plan names only where its test says so: none, where it
  /// is not to be there.
  private static func project(more sdks: [String] = []) -> String {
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
          B2 = { isa = PBXNativeTarget; name = Units; productType = "\(unitTests)"; buildConfigurationList = L6; };
          C3 = { isa = PBXNativeTarget; name = Screens; productType = "com.apple.product-type.bundle.ui-testing"; buildConfigurationList = L6; };
          D4 = { isa = PBXGroup; name = Units; };
          \(more)
          L5 = { isa = XCConfigurationList; buildConfigurations = (\(sdks.indices.map { "M\($0)" }.joined(separator: ", "))); };
          L6 = { isa = XCConfigurationList; buildConfigurations = (IOS); };
          IOS = { isa = XCBuildConfiguration; buildSettings = { SDKROOT = iphoneos; }; };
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

  private static func entry(
    _ identifier: String, _ name: String, _ keys: String = "",
    container: String? = "container:Notes.xcodeproj"
  ) -> String {
    #"{ \#(keys) "target" : \#(target(identifier, name, container: container)) }"#
  }

  private static func target(
    _ identifier: String, _ name: String, container: String? = "container:Notes.xcodeproj"
  ) -> String {
    let path = container.map { #""containerPath" : "\#($0)", "# } ?? ""
    return #"{ \#(path)"identifier" : "\#(identifier)", "name" : "\#(name)" }"#
  }

  private static func configuration(_ name: String, _ options: String = "") -> String {
    #"{ "id" : "\#(name)", "name" : "\#(name)", "options" : { \#(options) } }"#
  }

  /// What the check says of a plan with `entries`, or of one that is the text `written`, nil where it takes the plan. With no
  /// `project` or no `scheme` there is no such file, and with `isThePlanThere` false no plan.
  private func refusal(
    of entries: [String] = [screens, units], app: String = target("A1", "App"),
    options: String = "",
    configured: String = "", configurations: String? = nil,
    project made: String? = project(),
    scheme: String? = scheme(plans: ["Notes.xctestplan"]),
    written: String? = nil, isThePlanThere: Bool = true
  ) throws -> String? {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let project = folder.appending(path: "Notes.xcodeproj")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try made.map {
      try Data($0.utf8).write(to: project.appending(path: "project.pbxproj"))
    }
    let schemeFile = folder.appending(path: "Notes-iOS.xcscheme")
    try scheme.map { try Data($0.utf8).write(to: schemeFile) }
    let plan = folder.appending(path: "Notes.xctestplan")
    let text = """
      {
        "configurations" : [ \(configurations ?? Self.configuration("Only", configured)) ],
        "defaultOptions" : { \(options) "targetForVariableExpansion" : \(app) },
        "testTargets" : [ \(entries.joined(separator: ", ")) ]
      }
      """
    if isThePlanThere { try Data((written ?? text).utf8).write(to: plan) }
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
    let said = try #require(
      try refusal(of: [Self.screens, Self.units], app: Self.target("FF", "App")))
    #expect(said.contains(#"write "identifier" : "A1""#), "\(said)")
  }

  @Test func aTargetTheProjectDoesNotHaveIsRefused() throws {
    let said = try #require(try refusal(of: [Self.screens, Self.units, Self.entry("B2", "Gone")]))
    #expect(said.contains("name one of App Screens Units"), "\(said)")
  }

  @Test func aPlanThatNamesATargetTwiceIsRefused() throws {
    let said = try #require(try refusal(of: [Self.screens, Self.units, Self.units]))
    #expect(said.contains("names Units twice"), "\(said)")
    #expect(said.contains("leave one of its entries in testTargets"), "\(said)")
  }

  @Test func aConfigurationThatNamesAStaleTargetForTheVariablesIsRefused() throws {
    for (identifier, name, wanted) in [
      ("FF", "App", #"write "identifier" : "A1""#), ("A1", "Gone", "name one of App Screens Units"),
    ] {
      let key = #""targetForVariableExpansion" : \#(Self.target(identifier, name))"#
      let said = try #require(try refusal(configured: key), "\(name)")
      #expect(said.contains(#"in the options of the configuration "Only""#), "\(said)")
      #expect(said.contains(wanted), "\(said)")
    }
    let current = #""targetForVariableExpansion" : \#(Self.target("A1", "App"))"#
    #expect(try refusal(configured: current) == nil)
  }

  @Test(arguments: ["container:Other.xcodeproj", nil])
  func aTargetOfAnotherProjectIsRefusedWithTheContainerToWrite(container: String?) throws {
    let wanted = #"write "containerPath" : "container:Notes.xcodeproj""#
    let units = Self.entry("B2", "Units", container: container)
    let app = Self.target("A1", "App", container: container)
    for said in [
      try refusal(of: [Self.screens, units]), try refusal(app: app),
      try refusal(configured: #""targetForVariableExpansion" : \#(app)"#),
    ] {
      let said = try #require(said)
      #expect(said.contains(wanted), "\(said)")
      #expect(said.contains(container ?? "no container"), "\(said)")
    }
  }

  @Test func aPlanThatNamesATestTargetOfMacOSIsRefused() throws {
    let made = Self.project(more: ["SDKROOT = macosx;", "SDKROOT = macosx;"])
    let entries = [Self.screens, Self.units, Self.entry("E5", "More")]
    let said = try #require(try refusal(of: entries, project: made))
    #expect(said.contains("names More, a test target of macOS"), "\(said)")
    #expect(said.contains("remove its entry"), "\(said)")
  }

  @Test func aPlanThatNamesATestTargetWhosePlatformCannotBeToldIsRefused() throws {
    let made = Self.project(more: ["SDKROOT = auto;"])
    let entries = [Self.screens, Self.units, Self.entry("E5", "More")]
    let said = try #require(try refusal(of: entries, project: made))
    #expect(said.contains("its SDKROOT is auto"), "\(said)")
    #expect(said.contains("Write platform: iOS or platform: macOS"), "\(said)")
  }

  @Test func aPlanThatNamesATargetThatIsNoTestsIsRefused() throws {
    let said = try #require(try refusal(of: [Self.screens, Self.units, Self.entry("A1", "App")]))
    #expect(
      said.contains("names App, which is no test target but a com.apple.product-type.application"),
      "\(said)")
    #expect(said.contains("remove it"), "\(said)")
  }

  /// It is a key all the same, whatever Xcode would make of it.
  @Test func aPlanWithANullForWhetherTheTestsRunBesideEachOtherIsRefused() throws {
    let null = #""parallelizable" : null,"#
    for entries in [
      [Self.screens, Self.entry("B2", "Units", null)],
      [Self.entry("C3", "Screens", null), Self.units],
    ] {
      let said = try #require(try refusal(of: entries))
      #expect(said.contains("cannot be read as a test plan"), "\(said)")
      #expect(said.contains("parallelizable"), "\(said)")
    }
  }

  @Test func aPlanThatIsNotThereOrIsNoneIsRefusedWithTheCause() throws {
    let ofNone = try #require(try refusal(isThePlanThere: false))
    #expect(ofNone.contains("Notes.xctestplan cannot be read as a test plan"), "\(ofNone)")
    #expect(ofNone.contains("no such file"), "\(ofNone)")
    let ofNoJSON = try #require(try refusal(written: "no plan"))
    #expect(ofNoJSON.contains("cannot be read as a test plan"), "\(ofNoJSON)")
    #expect(ofNoJSON.contains("JSON"), "\(ofNoJSON)")
    let ofNoTargets = try #require(try refusal(written: #"{ "configurations" : [] }"#))
    #expect(ofNoTargets.contains("testTargets"), "\(ofNoTargets)")
  }

  @Test(arguments: [
    (nil, "no such file"), ("no project {", "Unexpected character"),
    ("( A1 )", "it is no dictionary"), ("{ archiveVersion = 1; }", #"it has no key "objects""#),
    (#"{ objects = ( A1 ); }"#, #"its "objects" is no dictionary of dictionaries"#),
    (#"{ objects = { A1 = App; }; }"#, #"its "objects" is no dictionary of dictionaries"#),
    (
      "{ objects = { A1 = { isa = PBXNativeTarget; name = App; }; }; }", #"A1 has no "productType""#
    ),
    (
      #"{ objects = { A1 = { isa = PBXNativeTarget; productType = "a.b"; }; }; }"#,
      #"A1 has no "name""#
    ),
  ])
  func aProjectThatIsNotThereOrIsNoneIsRefusedWithTheCause(made: String?, cause: String) throws {
    let said = try #require(try refusal(project: made))
    #expect(said.contains("project.pbxproj cannot be read as an Xcode project"), "\(said)")
    #expect(said.contains(cause), "\(said)")
    #expect(said.contains("Run `cd app && xcodegen generate`"), "\(said)")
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
