import Foundation
import ProcessRunner

/// What of an .xctestplan is looked at. Xcode writes no key for what stands at its default.
private struct Plan: Decodable {
  struct Named: Decodable {
    /// The project of the target, `container:` and its path from the plan's folder.
    let containerPath: String?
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

  /// Every place where the plan has options, by the words that a refusal names it with.
  var placesOfOptions: [(place: String, options: Options)] {
    (defaultOptions.map { [("defaultOptions", $0)] } ?? [])
      + configurations.map { ("the options of the configuration \"\($0.name)\"", $0.options) }
  }
}

private enum Kind: String {
  case unitTests = "com.apple.product-type.bundle.unit-test"
  case uiTests = "com.apple.product-type.bundle.ui-testing"
}

/// Refuses the plan at `path` where it does not run each test of its targets as it is to: the unit tests beside each
/// other in one process, the UI tests, which share the simulator's screen, one after another, and each test once.
/// Refuses it where it names a target that is not the project's or is no test target of iOS. Refuses the `project` that
/// cannot be read or whose iOS test targets the plan does not all name, and its made scheme at `scheme` where that runs
/// another plan or a test target beside this one. Gives the names of the plan's targets.
func refuseAWrongPlan(_ path: String, project: String, scheme: String) throws -> [String] {
  let plan: Plan
  do {
    plan = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: URL(filePath: path)))
  } catch {
    throw Refused("\(path) cannot be read as a test plan: \(error)")
  }
  let targets = try nativeTargets(of: project)
  var kinds: [Kind] = []
  var named: Set<String> = []
  for entry in plan.testTargets {
    let name = entry.target.name
    let target = try refuseAStaleTarget(
      entry.target, in: "testTargets", of: path, targets, of: project)
    guard let kind = Kind(rawValue: target.productType) else {
      throw Refused(
        "\(path) names \(name), which is no test target but a \(target.productType): remove it")
    }
    guard try isOfIOS(target, of: project) else {
      throw Refused(
        "\(path) names \(name), a test target of macOS in \(project), which no simulator runs: remove its entry from "
          + "testTargets")
    }
    guard named.insert(entry.target.identifier).inserted else {
      throw Refused("\(path) names \(name) twice: leave one of its entries in testTargets")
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
  for (place, options) in plan.placesOfOptions {
    guard let app = options.targetForVariableExpansion else { continue }
    _ = try refuseAStaleTarget(app, in: place, of: path, targets, of: project)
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
  let places = plan.placesOfOptions.filter(\.options.repeatsATest).map(\.place)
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
    guard let kind = Kind(rawValue: target.productType), try isOfIOS(target, of: project) else {
      continue
    }
    let order = kind == .uiTests ? "\"parallelizable\" : false, " : ""
    throw Refused(
      "\(path) does not name \(target.name), a test target of iOS in \(project), so none of its tests runs: write into "
        + "testTargets { \(order)\"target\" : { \"containerPath\" : \"\(container(of: project))\", "
        + "\"identifier\" : \"\(identifier)\", \"name\" : \"\(target.name)\" } }")
  }
}

/// Whether the test target is one of iOS, and not of macOS. Refuses one of which that cannot be told.
private func isOfIOS(_ target: NativeTarget, of project: String) throws -> Bool {
  switch target.sdks {
  case ["iphoneos"]: return true
  case ["macosx"]: return false
  default:
    let found = target.sdks.isEmpty ? "none" : target.sdks.sorted().joined(separator: " and ")
    throw Refused(
      "whether the tests of the test target \(target.name) of \(project) are to run by the plan cannot be told: its "
        + "SDKROOT is \(found), where iphoneos or macosx was looked for. Write platform: iOS or platform: macOS into its "
        + "target in the project.yml that the project is made from")
  }
}

/// How the plan names the project, which stands beside it.
private func container(of project: String) -> String {
  "container:\(URL(filePath: project).lastPathComponent)"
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
  func refused(_ cause: String) -> Refused {
    Refused(
      "\(file) cannot be read as an Xcode project: \(cause). Run `cd app && xcodegen generate`, which makes it"
    )
  }
  let read: Any
  do {
    read = try unsafe PropertyListSerialization.propertyList(
      from: Data(contentsOf: URL(filePath: file)), format: nil)
  } catch {
    throw refused("\(error)")
  }
  guard let project = read as? [String: Any] else { throw refused("it is no dictionary") }
  guard let held = project["objects"] else { throw refused("it has no key \"objects\"") }
  guard let objects = held as? [String: [String: Any]] else {
    throw refused("its \"objects\" is no dictionary of dictionaries")
  }
  var targets: [String: NativeTarget] = [:]
  for (identifier, object) in objects where object["isa"] as? String == "PBXNativeTarget" {
    func text(_ key: String) throws -> String {
      guard let text = object[key] as? String else {
        throw refused("its target \(identifier) has no \"\(key)\" that is a text")
      }
      return text
    }
    let list = object["buildConfigurationList"] as? String
    let configurations = list.flatMap { objects[$0]?["buildConfigurations"] as? [String] } ?? []
    let sdks = configurations.map {
      (objects[$0]?["buildSettings"] as? [String: Any])?["SDKROOT"] as? String ?? "none"
    }
    targets[identifier] = NativeTarget(
      name: try text("name"), productType: try text("productType"), sdks: Set(sdks))
  }
  return targets
}

/// Gives the project's target that `named` is, which stands at `place` in the plan at `path`.
private func refuseAStaleTarget(
  _ named: Plan.Named, in place: String, of path: String, _ targets: [String: NativeTarget],
  of project: String
) throws -> NativeTarget {
  let container = container(of: project)
  guard named.containerPath == container else {
    throw Refused(
      "\(path) names in \(place) the target \(named.name) of \(named.containerPath ?? "no container"), where \(project) "
        + "was looked for: write \"containerPath\" : \"\(container)\", or name a target of that project"
    )
  }
  if let target = targets[named.identifier], target.name == named.name { return target }
  guard let identifier = targets.first(where: { $0.value.name == named.name })?.key else {
    throw Refused(
      "\(path) names in \(place) the target \(named.name), which \(project) does not have: name one of "
        + targets.values.map(\.name).sorted().joined(separator: " "))
  }
  throw Refused(
    "\(path) names in \(place) the target \(named.name) by the identifier \(named.identifier), which in \(project) is "
      + "\(targets[named.identifier].map { "\($0.name)'s" } ?? "no target's"): write \"identifier\" : \"\(identifier)\""
  )
}
