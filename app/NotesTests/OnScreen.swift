import SwiftUI
import Testing
import UIKit

/// The windows of one test that stand on the simulator's screen. The main actor alone holds them: a `@Sendable` closure,
/// as `TemporaryFolder.atTheTestsEnd` takes, goes on whatever thread the test's end runs on, with all it holds.
@MainActor
final class TestWindows {
  private var windows: [UIWindow] = []

  func keep(_ window: UIWindow) { windows.append(window) }

  func letGo() {
    for window in windows {
      window.isHidden = true
      window.rootViewController = nil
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
  /// What `onScreen` needs.
  static var windows: Self { Self() }
}

private struct NoTestWindows: Error, CustomStringConvertible {
  let description =
    "this test puts a view on the screen with no one to take it off: write @Test(.windows), or @Suite(.windows) for each test of a suite"
}

/// `view` in a window on the simulator's screen until the test ends.
@MainActor
func onScreen(
  _ view: some View, in makeWindow: (UIWindowScene) -> UIWindow = { UIWindow(windowScene: $0) }
) async throws -> UIWindow {
  guard let windows = TestWindowsTrait.current else { throw NoTestWindows() }
  let scene = try #require(
    UIApplication.shared.connectedScenes.first as? UIWindowScene, "the test's app has no scene")
  let window = makeWindow(scene)
  window.rootViewController = UIHostingController(rootView: view)
  window.makeKeyAndVisible()
  windows.keep(window)
  return window
}
