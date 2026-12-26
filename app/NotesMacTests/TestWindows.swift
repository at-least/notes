import AppKit
import Testing

/// The windows of one test that show the app's views. The main actor alone holds them: a `@Sendable` closure, as
/// `TemporaryFolder.atTheTestsEnd` takes, goes on whatever thread the test's end runs on, with all it holds.
@MainActor
final class TestWindows {
  private var windows: [NSWindow] = []

  func keep(_ window: NSWindow) { windows.append(window) }

  func letGo() {
    for window in windows {
      if window.isVisible { Issue.record("the test showed its window on the screen") }
      window.contentView = nil
    }
    windows = []
  }
}

/// Lets go of the test's windows once the test ends, before its end returns.
struct TestWindowsTrait: TestTrait, SuiteTrait, TestScoping {
  @TaskLocal static var current: TestWindows?

  var isRecursive: Bool { true }

  func provideScope(
    for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
  ) async throws {
    let windows = TestWindows()
    do {
      try await Self.$current.withValue(windows) { try await function() }
    } catch {
      await windows.letGo()
      throw error
    }
    await windows.letGo()
  }
}

extension Trait where Self == TestWindowsTrait {
  /// What `NotesOnAMac.screen()` needs.
  static var windows: Self { Self() }
}

struct NoTestWindows: Error, CustomStringConvertible {
  let description =
    "this test shows a screen with no one to take it down: write @Test(.windows), or @Suite(.windows) for each test of a suite"
}
