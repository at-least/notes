import AppKit

@testable import Notes

/// A window that no test orders front: it is on no screen, and never the key one.
@MainActor
func windowNeverShown() -> NSWindow {
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled, .resizable],
    backing: .buffered, defer: true)
  window.isReleasedWhenClosed = false
  return window
}

extension NSTextView {
  /// Types `text` at the caret as a key does, which ends an input method's composing.
  func type(_ text: String) {
    insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
  }

  /// The words that an input method composes at `location`, or in place of those it composes there already. None takes them
  /// back.
  func compose(_ words: String, at location: Int? = nil) {
    if let location { setSelectedRange(NSRange(location: location, length: 0)) }
    setMarkedText(
      words, selectedRange: NSRange(location: (words as NSString).length, length: 0),
      replacementRange: NSRange(location: NSNotFound, length: 0))
  }
}
