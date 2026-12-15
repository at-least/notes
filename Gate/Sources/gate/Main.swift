import NotesGate
import OneGate

gateMain(
  test: TestCommand { _ in
    // two checkouts' runs share the machine's cores, and a UI test fails when another run takes them
    try holdTheGateLock(named: "notes")
    return parts.map(\.part)
  },
  commands: [
    // whether a change is merged on the record and not gated again
    Command("passed") { _, _ in
      if let why = try whyNotPassed(repository: ".") { throw Refused(why) }
      say(.passed("gate: the whole gate passed on these files"))
    }
  ])
