import Foundation
import SwiftUI
import Synchronization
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

  /// Held by nothing else, it is gone, and UIKit frees it on the main thread.
  @Test @MainActor
  func theWindowOfAnEndedTestIsLetGoOnTheMainThread() async throws {
    let end = End()
    try await inATestOfItsOwn {
      _ = try await onScreen(Color.clear) { EndNotingWindow(windowScene: $0, noting: end) }
    }
    try await waitUntil("the end of the window") { end.onMain.withLock { $0 } != nil }
    #expect(end.onMain.withLock { $0 } == true, "the window was let go off the main thread")
  }
}

@MainActor
private final class Kept {
  var window: UIWindow?
}

/// Whether the window's end came on the main thread, once it has come.
private final class End: Sendable {
  let onMain = Mutex<Bool?>(nil)
}

private final class EndNotingWindow: UIWindow {
  private let end: End

  init(windowScene: UIWindowScene, noting end: End) {
    self.end = end
    super.init(windowScene: windowScene)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { nil }

  deinit {
    let isMain = Thread.isMainThread
    end.onMain.withLock { $0 = isMain }
  }
}
