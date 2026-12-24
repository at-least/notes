import Foundation
import ProcessRunner

// Refuses a test plan of the app that would run a test alone, switch one off, or name a target that the Xcode project does
// not have. Run from the repository's root, once the project is made.
let words = CommandLine.arguments.dropFirst()
guard words.count == 2, let plan = words.first, let project = words.last else {
  print("test-plan takes the test plan and the Xcode project: one-gate.json gives both")
  exit(2)
}
do {
  let names = try refuseAWrongPlan(plan, project: project)
  print("\(plan): names the project's own targets: \(names.joined(separator: " "))")
} catch {
  print("error: \(error)")
  exit(1)
}
