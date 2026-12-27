import SwiftUI
import Testing
import UIKit

/// Each test here begins and ends a test of its own, so its suite takes neither trait of the one it begins.
@Suite
struct OnScreenTests {
  private func inATestOfItsOwn(_ body: @escaping @MainActor @Sendable () async throws -> Void)
    async throws
  {
    try await TemporaryFolderTrait(places: Places(1)).provideScope(
      for: try #require(Test.current), testCase: nil
    ) {
      try await TestWindowsTrait().provideScope(
        for: try #require(Test.current), testCase: nil, performing: body)
    }
  }

  @Test @MainActor
  func theWindowOfAnEndedTestIsHiddenAndLetsItsViewsGoBeforeItsEndReturns() async throws {
    let kept = Kept()
    try await inATestOfItsOwn { kept.window = try await onScreen(Color.clear) }
    let window = try #require(kept.window)
    #expect(window.isHidden, "the window of an ended test is still on the screen")
    #expect(window.rootViewController == nil, "the window of an ended test still holds its views")
  }
}

@MainActor
private final class Kept {
  var window: UIWindow?
}
