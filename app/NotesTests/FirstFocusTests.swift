import SwiftUI
import Testing
import UIKit

@testable import Notes_iOS

@Suite @MainActor
struct FirstFocusTests {
  /// What the sheet was doing when its form took the focus. A form focused on appear finds the sheet's view still under
  /// the slide's "position" animation (measured on an iPhone 17 Pro simulator of the mini, iOS 27.2, 2026-12-18: 6 ms
  /// into a 517 ms slide).
  @MainActor
  final class AtTheFocus {
    var animations: [String]?
  }

  @Test
  func aSheetsFormTakesItsFirstFocusOnlyOnceTheSheetHasSlidIn() async throws {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
      "the app the unit tests run in has no window scene")
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIViewController()
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    let atTheFocus = AtTheFocus()
    let sheet = UIHostingController(rootView: AnyView(EmptyView()))
    sheet.rootView = AnyView(
      Color.clear.takesFirstFocus { [weak sheet] in
        atTheFocus.animations =
          sheet?.presentationController?.presentedView?.layer.animationKeys() ?? []
      })
    var presented = false
    window.rootViewController?.present(sheet, animated: true) { presented = true }

    let bound = Duration.seconds(60)
    let began = ContinuousClock.now
    while !presented, ContinuousClock.now - began < bound {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(presented, "the sheet did not finish coming in within \(bound)")
    let animations = try #require(
      atTheFocus.animations, "the sheet came in and its form never took the focus")
    #expect(
      animations.isEmpty,
      "the form took the focus while the sheet still slid in, under the animations \(animations)")
  }
}
