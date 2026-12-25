import Foundation
import NotesSync

#if os(macOS)
  @testable import Notes
#else
  @testable import Notes_iOS
#endif

// The tests of this target run beside each other and share the main actor, so how long a thing took says nothing. A test
// waits for what happens, ends the model's own waits itself, and looks for what must not happen once the thing behind
// which it would have come has ended.

struct DidNot: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

/// When an event that never comes is given up. No test passes or fails by it, so it is wide.
let longestWait = Duration.seconds(60)

/// Ends with the event, which is looked for once more as the bound is over.
@MainActor
func waitUntil(
  _ what: String, within bound: Duration = longestWait,
  _ condition: @MainActor () async throws -> Bool
) async throws {
  let began = ContinuousClock.now
  while true {
    let isLastLook = ContinuousClock.now - began >= bound
    if try await condition() { return }
    guard !isLastLook else { throw DidNot("waited \(bound) for \(what), which did not come") }
    try await Task.sleep(for: .milliseconds(10))
  }
}

/// Runs `work` beside the test and returns once it has ended. For what waits for the model while the test holds back a
/// derivation: a plain `await` of it would hang, and not fail, where the app needs the derivation first.
@MainActor
func waitUntilEnded(_ what: String, _ work: @escaping @MainActor () async -> Void) async throws {
  var hasEnded = false
  Task {
    await work()
    hasEnded = true
  }
  try await waitUntil("the end of \(what)") { hasEnded }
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
  private(set) var now = Duration.zero
  private var waits: [(length: Duration, end: Duration, work: @MainActor () async -> Void)] = []

  /// Runs once, as the model next asks for a wait and before it goes on: a test stands there at a place in the model's work
  /// that may be neither an act nor a derivation, which it can hold.
  var asTheNextWaitIsAskedFor: (@MainActor () -> Void)?

  nonisolated init() {}

  func runAfter(_ wait: Duration, _ work: @escaping @MainActor () async -> Void) {
    waits.append((wait, now + wait, work))
    let standing = asTheNextWaitIsAskedFor
    asTheNextWaitIsAskedFor = nil
    standing?()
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

  /// Ends the wait of `length` that was asked for last, and none of those that are over before it: `pass` would run them
  /// first, and one whose work the test holds keeps it from this one, which in the app goes on beside it.
  func endTheLastWait(of length: Duration) async throws {
    guard let last = waits.lastIndex(where: { $0.length == length }) else {
      throw DidNot("the model asked for no wait of \(length)")
    }
    let wait = waits.remove(at: last)
    now = wait.end
    await wait.work()
  }
}

/// Stands before each derivation of a test's models, or before each of their reads of the list, which else ends in a time
/// of its own.
actor DerivationGate {
  private var isClosed = false
  private var held: [CheckedContinuation<Void, Never>] = []

  var heldCount: Int { held.count }

  func close() { isClosed = true }

  func open() {
    isClosed = false
    letTheHeldGoOn()
  }

  /// Those held now stay so, and none after them is held.
  func letTheNextOnesPass() { isClosed = false }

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
