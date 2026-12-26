import Foundation
import ProcessRunner

// Refuses a test plan of the app that would run a test alone or twice, switch one off, name a target that is not the
// Xcode project's or is no test target of iOS, or leave one of those out. Refuses a project that cannot be read, and a
// scheme that runs anything but that plan. Run from the repository's root, once the project is made, and its schemes with
// it.
let words = Array(CommandLine.arguments.dropFirst())
guard words.count == 3 else {
  print(
    "test-plan takes the test plan, the Xcode project and the made scheme: one-gate.json gives all three"
  )
  exit(2)
}
let (plan, project, scheme) = (words[0], words[1], words[2])
do {
  let names = try refuseAWrongPlan(plan, project: project, scheme: scheme)
  print("\(plan): the one plan of \(scheme), names \(names.joined(separator: " "))")
} catch {
  print("error: \(error)")
  exit(1)
}
