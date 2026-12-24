import Foundation
import ProcessRunner

/// What of an .xctestplan is looked at. Xcode writes no key for what stands at its default.
private struct Plan: Decodable {
  struct Named: Decodable {
    let identifier: String
    let name: String
  }
  struct TestTarget: Decodable {
    let target: Named
    let parallelizable: Bool?
    let enabled: Bool?
    let holdsAChoiceOfTests: Bool

    enum CodingKeys: String, CodingKey {
      case target, parallelizable, enabled, skippedTests, selectedTests, skippedTags, selectedTags
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      target = try container.decode(Named.self, forKey: .target)
      // A null is a key all the same, and is refused as one that is no Bool
      parallelizable =
        container.contains(.parallelizable)
        ? try container.decode(Bool.self, forKey: .parallelizable) : nil
      enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
      holdsAChoiceOfTests = [.skippedTests, .selectedTests, .skippedTags, .selectedTags]
        .contains(where: container.contains)
    }
  }
  struct Options: Decodable {
    let targetForVariableExpansion: Named?
    let repeatsATest: Bool

    enum CodingKeys: String, CodingKey {
      case targetForVariableExpansion, testRepetitionMode
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      targetForVariableExpansion = try container.decodeIfPresent(
        Named.self, forKey: .targetForVariableExpansion)
      repeatsATest = container.contains(.testRepetitionMode)
    }
  }
  struct Configuration: Decodable {
    let name: String
    let options: Options
  }

  let testTargets: [TestTarget]
  let defaultOptions: Options?
  let configurations: [Configuration]
}

private enum Kind: String {
  case unitTests = "com.apple.product-type.bundle.unit-test"
  case uiTests = "com.apple.product-type.bundle.ui-testing"
}

/// Refuses the plan at `path` where it does not run each test of its targets as it is to: the unit tests beside each other
/// in one process, the UI tests, which share the simulator's screen, one after another, and each test once. Refuses the
/// `project` whose iOS test targets the plan does not all name, and its made scheme at `scheme` where that runs another plan
/// or a test target beside this one. Gives the names of the plan's targets.
func refuseAWrongPlan(_ path: String, project: String, scheme: String) throws -> [String] {
  let plan: Plan
  do {
    plan = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: URL(filePath: path)))
  } catch {
    throw Refused("\(path) cannot be read as a test plan: \(error)")
  }
  let targets = try nativeTargets(of: project)
  var kinds: [Kind] = []
  for entry in plan.testTargets {
    let name = entry.target.name
    let productType = try refuseAStaleIdentifier(entry.target, in: path, targets, of: project)
    guard let kind = Kind(rawValue: productType) else {
      throw Refused(
        "\(path) names \(name), which is no test target but a \(productType): remove it")
    }
    kinds.append(kind)
    guard entry.enabled != false, !entry.holdsAChoiceOfTests else {
      throw Refused(
        "\(path) switches tests of \(name) off: remove the keys \"enabled\", \"skippedTests\", \"selectedTests\", "
          + "\"skippedTags\" and \"selectedTags\" from its entry")
    }
    switch kind {
    case .unitTests:
      guard entry.parallelizable == nil else {
        throw Refused(
          "\(path) gives \(name) the key \"parallelizable\": with false each unit test runs alone and holds the Mac's "
            + "one simulator turn for minutes, and with true they run in processes of their own and xcodebuild does not "
            + "say why a test failed: remove the key, and they run beside each other in one process"
        )
      }
    case .uiTests:
      guard entry.parallelizable == false else {
        throw Refused(
          "\(path) does not say that the tests of \(name) run one after another, and they share the simulator's screen: "
            + "write \"parallelizable\" : false into its entry")
      }
    }
  }
  guard kinds.contains(.unitTests), kinds.contains(.uiTests) else {
    throw Refused(
      "\(path) names \(kinds.contains(.unitTests) ? "no UI test target" : "no unit test target"), so the gate's step of "
        + "those tests would run none: write the target's entry into testTargets again")
  }
  if let app = plan.defaultOptions?.targetForVariableExpansion {
    _ = try refuseAStaleIdentifier(app, in: path, targets, of: project)
  }
  try refuseMoreThanOneConfiguration(of: plan, at: path)
  try refuseASecondTry(in: plan, at: path)
  try refuseATestTargetLeftOut(of: plan, at: path, targets, of: project)
  try refuseAnotherRun(than: path, by: scheme)
  return plan.testTargets.map(\.target.name)
}

/// Each test runs once for each configuration of the plan.
private func refuseMoreThanOneConfiguration(of plan: Plan, at path: String) throws {
  guard plan.configurations.count != 1 else { return }
  let names = plan.configurations.map { "\"\($0.name)\"" }.joined(separator: " and ")
  guard !names.isEmpty else {
    throw Refused(
      "\(path) has no configuration, where one was looked for: write into \"configurations\" "
        + "{ \"id\" : \"\(UUID().uuidString)\", \"name\" : \"Test Scheme Action\", \"options\" : { } }"
    )
  }
  throw Refused(
    "\(path) has \(plan.configurations.count) configurations, \(names), and each test runs once for each: leave one of "
      + "them in \"configurations\"")
}

private func refuseASecondTry(in plan: Plan, at path: String) throws {
  var places: [String] = []
  if plan.defaultOptions?.repeatsATest == true { places.append("defaultOptions") }
  for configuration in plan.configurations where configuration.options.repeatsATest {
    places.append("the options of the configuration \"\(configuration.name)\"")
  }
  guard places.isEmpty else {
    throw Refused(
      "\(path) has a test run more than once, and a second try makes a failure a pass: remove the keys "
        + "\"testRepetitionMode\" and \"maximumTestRepetitions\" from \(places.joined(separator: " and from "))"
    )
  }
}

/// A test target of iOS that the plan does not name is built by nothing and run by nothing, and nothing says so.
private func refuseATestTargetLeftOut(
  of plan: Plan, at path: String, _ targets: [String: NativeTarget], of project: String
) throws {
  let named = Set(plan.testTargets.map(\.target.identifier))
  for (identifier, target) in targets.sorted(by: { $0.value.name < $1.value.name })
  where !named.contains(identifier) {
    guard let kind = Kind(rawValue: target.productType) else { continue }
    switch target.sdks {
    case ["macosx"]: continue
    case ["iphoneos"]:
      let order = kind == .uiTests ? "\"parallelizable\" : false, " : ""
      throw Refused(
        "\(path) does not name \(target.name), a test target of iOS in \(project), so none of its tests runs: write into "
          + "testTargets { \(order)\"target\" : { \"containerPath\" : "
          + "\"container:\(URL(filePath: project).lastPathComponent)\", \"identifier\" : \"\(identifier)\", "
          + "\"name\" : \"\(target.name)\" } }")
    default:
      let found = target.sdks.isEmpty ? "none" : target.sdks.sorted().joined(separator: " and ")
      throw Refused(
        "\(path) does not name the test target \(target.name) of \(project), and whether its tests are to run here cannot "
          + "be told: its SDKROOT is \(found), where iphoneos or macosx was looked for. Write platform: iOS or "
          + "platform: macOS into its target in the project.yml that the project is made from")
    }
  }
}

/// Refuses the scheme where its tests are not those of the plan at `path` alone. The scheme is made with the project, so what
/// is to be written goes into the project.yml.
private func refuseAnotherRun(than path: String, by scheme: String) throws {
  let read: XMLDocument
  do {
    read = try XMLDocument(contentsOf: URL(filePath: scheme))
  } catch {
    throw Refused(
      "\(scheme) cannot be read as a scheme: \(error). Run `cd app && xcodegen generate`, which makes it"
    )
  }
  let name = URL(filePath: scheme).deletingPathExtension().lastPathComponent
  func values(_ place: String) throws -> [String] {
    try read.nodes(forXPath: "/Scheme/TestAction\(place)").compactMap(\.stringValue)
  }
  let plan = URL(filePath: path).lastPathComponent
  let plans = try values("/TestPlans/TestPlanReference/@reference")
  let beside = try read.nodes(forXPath: "/Scheme/TestAction/Testables/*").map {
    try $0.nodes(forXPath: "BuildableReference/@BlueprintName").first?.stringValue
      ?? "one with no name"
  }
  let runsThePlan = plans == ["container:\(plan)"]
  guard !runsThePlan || !beside.isEmpty else { return }
  let found =
    (plans.isEmpty ? ["no test plan"] : plans)
    + (beside.isEmpty ? [] : ["the test targets \(beside.joined(separator: " "))"])
  var toWrite: [String] = []
  if !runsThePlan {
    toWrite.append("write testPlans: [{ path: \(plan), defaultPlan: true }], and no other plan")
  }
  if !beside.isEmpty {
    toWrite.append("take targets: out, and name in \(plan) each of those targets that is of iOS")
  }
  throw Refused(
    "\(scheme) runs \(found.joined(separator: " and ")), where \(plan) alone was looked for: under schemes: \(name): test: "
      + "in the project.yml that it is made from, \(toWrite.joined(separator: "; and "))")
}

private struct NativeTarget {
  let name: String
  let productType: String
  /// What its configurations are built with, by the names that Xcode gives: iphoneos, macosx.
  let sdks: Set<String>
}

/// The project's targets, each by its identifier.
private func nativeTargets(of project: String) throws -> [String: NativeTarget] {
  let file = "\(project)/project.pbxproj"
  guard
    let read = try? unsafe PropertyListSerialization.propertyList(
      from: Data(contentsOf: URL(filePath: file)), format: nil),
    let objects = (read as? [String: Any])?["objects"] as? [String: [String: Any]]
  else {
    throw Refused("\(file) cannot be read as an Xcode project: run `cd app && xcodegen generate`")
  }
  return objects.compactMapValues { object in
    guard object["isa"] as? String == "PBXNativeTarget", let name = object["name"] as? String,
      let productType = object["productType"] as? String
    else { return nil }
    let list = object["buildConfigurationList"] as? String
    let configurations = list.flatMap { objects[$0]?["buildConfigurations"] as? [String] } ?? []
    let sdks = configurations.map {
      (objects[$0]?["buildSettings"] as? [String: Any])?["SDKROOT"] as? String ?? "none"
    }
    return NativeTarget(name: name, productType: productType, sdks: Set(sdks))
  }
}

/// Gives the product type of the target that `named` is.
private func refuseAStaleIdentifier(
  _ named: Plan.Named, in path: String, _ targets: [String: NativeTarget], of project: String
) throws -> String {
  if let target = targets[named.identifier], target.name == named.name { return target.productType }
  guard let identifier = targets.first(where: { $0.value.name == named.name })?.key else {
    throw Refused(
      "\(path) names the target \(named.name), which \(project) does not have: name one of "
        + targets.values.map(\.name).sorted().joined(separator: " "))
  }
  throw Refused(
    "\(path) names the target \(named.name) by the identifier \(named.identifier), which in \(project) is "
      + "\(targets[named.identifier].map { "\($0.name)'s" } ?? "no target's"): write \"identifier\" : \"\(identifier)\""
  )
}
