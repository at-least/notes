import NotesGate
import OneGate

gateMain(
  on: [.linux, .macOS],
  test: TestCommand { _ in
    // two checkouts' runs share the machine's cores, and a UI test fails when another run takes them
    try holdTheGateLock(named: "notes")
    return parts.map(\.part)
  })
