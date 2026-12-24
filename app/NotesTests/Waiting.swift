import Foundation
import NotesSync

@testable import Notes_iOS

// The tests of this target run beside each other and share the main actor, so how long a thing took says nothing. A test
// waits for what happens, ends the model's own waits itself, and looks for what must not happen once the thing behind
// which it would have come has ended.

struct DidNot: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

/// Ends with the event; the bound only says when an event that never comes is given up, so it is wide.
@MainActor
func waitUntil(_ what: String, _ condition: @MainActor () async throws -> Bool) async throws {
  let bound = Duration.seconds(60)
  let began = ContinuousClock.now
  while ContinuousClock.now - began < bound {
    if try await condition() { return }
    try await Task.sleep(for: .milliseconds(10))
  }
  throw DidNot("waited \(bound) for \(what), which did not come")
}

/// Ends once the clock that dates the rows stands on a later millisecond, so that what is written next has a later date.
@MainActor
func theNextMillisecond() async {
  let now = millisecondsSince1970()
  while millisecondsSince1970() <= now { await Task.yield() }
}

/// The time by which the models of one test wait (`RunAfter`): it stands until the test lets some of it pass.
@MainActor
final class TestTime {
  private var now = Duration.zero
  private var waits: [(end: Duration, work: @MainActor () async -> Void)] = []

  nonisolated init() {}

  func runAfter(_ wait: Duration, _ work: @escaping @MainActor () async -> Void) {
    waits.append((now + wait, work))
  }

  /// Ends the waits that are over once `time` more has passed, in their order, and returns once what each of them runs has
  /// ended.
  func pass(_ time: Duration) async {
    let end = now + time
    while let next = waits.indices.filter({ waits[$0].end <= end }).min(by: {
      waits[$0].end < waits[$1].end
    }) {
      let wait = waits.remove(at: next)
      now = wait.end
      await wait.work()
    }
    now = end
  }
}

/// Stands before each derivation of a test's models, which else ends in a time of its own.
actor DerivationGate {
  private var isClosed = false
  private var held: [CheckedContinuation<Void, Never>] = []

  var heldCount: Int { held.count }

  func close() { isClosed = true }

  func open() {
    isClosed = false
    letTheHeldGoOn()
  }

  /// Ends the wait of those held now; the gate stays as it is, so the next derivation is held by a closed one.
  func letTheHeldGoOn() {
    for derivation in held { derivation.resume() }
    held = []
  }

  func pass() async {
    guard isClosed else { return }
    await withCheckedContinuation { held.append($0) }
  }
}
