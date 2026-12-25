import AppKit
import Testing

@testable import Notes

/// The least that the other tests of this folder stand on: a window that is never shown takes a first responder, and its
/// text view composes.
@MainActor
@Test func aTextViewOfAWindowThatIsNeverShownHasTheFocusAndComposes() throws {
  let window = windowNeverShown()
  let scrollView = FocusTextView.scrollableTextView()
  let editor = try #require(scrollView.documentView as? FocusTextView)
  window.contentView = scrollView
  #expect(window.makeFirstResponder(editor))
  #expect(window.firstResponder === editor)

  editor.string = "A"
  editor.compose("ㄅㄆ", at: 1)
  #expect(editor.string == "Aㄅㄆ")
  #expect(editor.markedRange() == NSRange(location: 1, length: 2))
  editor.unmarkText()
  #expect(editor.string == "Aㄅㄆ")
  #expect(!editor.hasMarkedText())
  #expect(!window.isVisible)
}
