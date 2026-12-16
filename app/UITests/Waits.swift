import XCTest

/// Whether `condition` comes true within `timeout` seconds: looked at at once, and again until then.
///
/// Every wait of a UI test for something is this one or the two below, as XCTest's own take their first look a second
/// after they are called (the gate's rule look-before-waiting). A sleep stands only where nothing on the screen tells
/// that the time has come.
@MainActor
func comesTrue(within timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
  let end = Date(timeIntervalSinceNow: timeout)
  while true {
    if condition() { return true }
    guard Date() < end else { return false }
    // the run loop, not a sleep: XCTest tells the test of the app's end and its state on the main thread
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
  }
}

extension XCUIElement {
  /// True at once for one that is there already: after an act that replaces an element by one the same query finds, wait
  /// for what only the new one has.
  func appears(within timeout: TimeInterval) -> Bool {
    comesTrue(within: timeout) { exists }
  }

  /// True at once for one not there yet: wait for an element that stands before the act that takes it away.
  func leaves(within timeout: TimeInterval) -> Bool {
    comesTrue(within: timeout) { !exists }
  }
}
