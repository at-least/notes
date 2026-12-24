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
  struct Options: Decodable { let targetForVariableExpansion: Named? }

  let testTargets: [TestTarget]
  let defaultOptions: Options?
}

private enum Kind: String {
  case unitTests = "com.apple.product-type.bundle.unit-test"
  case uiTests = "com.apple.product-type.bundle.ui-testing"
}

/// Refuses the plan at `path` where it does not run each test of its targets as it is to: the unit tests beside each other
/// in one process, the UI tests, which share the simulator's screen, one after another. Gives the names of its targets.
func refuseAWrongPlan(_ path: String, project: String) throws -> [String] {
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
  return plan.testTargets.map(\.target.name)
}

private struct NativeTarget {
  let name: String
  let productType: String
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
    return NativeTarget(name: name, productType: productType)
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
