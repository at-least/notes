import OneGate

/// Whether this system leaves no part to another, so that its record is of the whole gate.
#if os(macOS)
  public let runsEveryPart = true
#else
  public let runsEveryPart = false
#endif

/// Why the whole gate has not passed on the files as they are, or nil when it has. A system that leaves a part to
/// another, which `runsEveryPart` says, records a pass of the others alone.
public func whyNotPassed(repository: String, runsEveryPart: Bool = runsEveryPart) throws -> String?
{
  guard runsEveryPart else {
    return
      "this system leaves the app part to macOS, so no record here is of the whole gate: run gate passed in the mini's "
      + "checkout"
  }
  guard try passIsRecorded(parts.map(\.name), repository: repository) else {
    return
      "no pass of every step on this system and Swift is recorded for these files: run gate test --all"
  }
  return nil
}
