import AppKit
import NotesSync
import Testing

@testable import Notes

/// The Mac's editor on the app's own notes screen, in a window that is never shown.
@MainActor
@Suite(.temporaryFolder, .windows)
struct EditorTests {
  @Test
  func aSyncsTextReplacesTheOneInTheEditorWithTheCaretAtItsEndAndNoUndoBringsTheOldOneBack()
    async throws
  {
    let notes = try await NotesOnAMac()
    let id = try await notes.note("A")
    let editor = try await notes.screen().editor(showing: "A")
    editor.type("b")
    try #require(editor.history.canUndo)
    await notes.model.settled()
    await notes.model.syncNow()
    editor.setSelectedRange(NSRange(location: 0, length: 1))

    try await notes.sync("from the phone", into: id)
    try await waitUntil("the sync's text in the editor") { editor.string == "from the phone" }
    #expect(editor.selectedRange() == NSRange(location: 14, length: 0))
    editor.undo(nil)
    #expect(editor.string == "from the phone", "an undo took the text of before the sync back in")
    await notes.model.settled()
    #expect(try await notes.text(of: id) == "from the phone")
  }

  /// The screen is made anew twice: a Lock press that the server does not answer holds the editor and lets it go.
  @Test
  func anUpdateThatChangesNoTextLeavesTheSelectionAndTheUndoHistory() async throws {
    let notes = try await NotesOnAMac()
    _ = try await notes.note("one two")
    let screen = try notes.screen()
    let editor = try await screen.editor(showing: "one two")
    editor.setSelectedRange(NSRange(location: 7, length: 0))
    editor.type(" three")
    await notes.model.settled()
    editor.setSelectedRange(NSRange(location: 4, length: 3))

    await notes.recordReads.close()
    notes.model.pressLock()
    try await waitUntil("the hold of the editor") {
      screen.layOut()
      return !editor.isEditable
    }
    await notes.api.stop()
    await notes.recordReads.open()
    try await waitUntil("the end of the hold") {
      screen.layOut()
      return editor.isEditable
    }
    try #require(notes.model.lockPress?.failure == .noConnectionToLock)
    #expect(editor.string == "one two three")
    #expect(editor.selectedRange() == NSRange(location: 4, length: 3))
    editor.undo(nil)
    #expect(editor.string == "one two", "the update took the undo history")
  }

  /// AppKit tells the editor's delegate of an undo and of a redo where the view has a layout manager, and else of neither.
  @Test(arguments: [false, true])
  func anUndoAndARedoAreEachWrittenIntoTheNoteOnce(isToldByAppKit: Bool) async throws {
    let notes = try await NotesOnAMac()
    let id = try await notes.note("A")
    let editor = try await notes.screen().editor(showing: "A")
    if isToldByAppKit { _ = unsafe editor.layoutManager }
    try #require((editor.textLayoutManager == nil) == isToldByAppKit)
    editor.setSelectedRange(NSRange(location: 1, length: 0))
    editor.type("b")
    await notes.model.settled()
    try #require(try await notes.text(of: id) == "Ab")

    editor.undo(nil)
    #expect(notes.model.actsLeft == 1, "the undo is not one edit")
    await notes.model.settled()
    #expect(try await notes.text(of: id) == "A")
    editor.redo(nil)
    #expect(notes.model.actsLeft == 1, "the redo is not one edit")
    await notes.model.settled()
    #expect(try await notes.store.notes().map(\.text) == ["Ab"], "a copy was made")
  }

  @Test
  func anUndoIsInTheNoteThatIsLeftRightAfterIt() async throws {
    let notes = try await NotesOnAMac()
    let other = try await notes.note("other")
    let id = try await notes.note("A")
    let screen = try notes.screen()
    let editor = try await screen.editor(showing: "A")
    editor.setSelectedRange(NSRange(location: 1, length: 0))
    editor.type("b")
    await notes.model.settled()

    editor.undo(nil)
    notes.model.select(other)
    _ = try await screen.editor(showing: "other")
    await notes.model.settled()
    #expect(try await notes.text(of: id) == "A")
    #expect(try await notes.text(of: other) == "other")
    #expect(try await notes.store.notes().count == 2, "a copy was made")
  }

  @Test
  func wordsBeingComposedStayAsASyncBringsAnotherTextAndBothTextsAreKept() async throws {
    let notes = try await NotesOnAMac()
    let id = try await notes.note("A")
    let screen = try notes.screen()
    let editor = try await screen.editor(showing: "A")
    editor.compose("ㄅㄆ", at: 1)

    try await notes.sync("A, phone", into: id)
    try await screen.gives("A, phone", to: editor)
    #expect(editor.string == "Aㄅㄆ", "the sync's text took the words being composed")
    #expect(editor.hasMarkedText())
    editor.unmarkText()
    await notes.model.settled()
    let texts = try await notes.store.notes().map { $0.text ?? "" }
    #expect(texts.contains("Aㄅㄆ"))
    #expect(texts.contains { $0.contains("A, phone") }, "the other device's text is gone: \(texts)")
  }

  /// An input method takes its words back by a composing of none (Escape).
  @Test(arguments: [false, true])
  func wordsTakenBackLeaveTheNotesNewestTextInTheEditor(isSynced: Bool) async throws {
    let notes = try await NotesOnAMac()
    let id = try await notes.note("A")
    let screen = try notes.screen()
    let editor = try await screen.editor(showing: "A")
    editor.compose("ㄅㄆ", at: 1)
    if isSynced {
      try await notes.sync("A, phone", into: id)
      try await screen.gives("A, phone", to: editor)
    }

    editor.compose("")
    let newest = isSynced ? "A, phone" : "A"
    #expect(editor.string == newest)
    editor.type("!")
    await notes.model.settled()
    #expect(try await notes.store.notes().map(\.text) == [newest + "!"])
  }

  @Test
  func wordsBeingComposedAsTheNoteIsLeftAreInItAndWhatIsTypedAfterIsInTheOtherNote() async throws {
    let notes = try await NotesOnAMac()
    let other = try await notes.note("other")
    let id = try await notes.note("A")
    let screen = try notes.screen()
    try await screen.editor(showing: "A").compose("ㄅㄆ", at: 1)

    notes.model.select(other)
    let editor = try await screen.editor(showing: "other")
    editor.setSelectedRange(NSRange(location: 5, length: 0))
    editor.type("!")
    await notes.model.settled()
    #expect(try await notes.text(of: id) == "Aㄅㄆ")
    #expect(try await notes.text(of: other) == "other!")
  }

  @Test
  func wordsBeingComposedAsLockIsPressedAreInTheLockedNote() async throws {
    let notes = try await NotesOnAMac()
    let id = try await notes.note("A")
    let editor = try await notes.screen().editor(showing: "A")
    editor.compose("ㄅㄆ", at: 1)

    notes.model.pressLock()
    #expect(!editor.hasMarkedText(), "the press left the words to the hold of the editor")
    try await notes.locked()
    #expect(try await notes.lockedText(of: id) == "Aㄅㄆ")
    #expect(try await notes.store.notes().count == 1, "the words are in a note of their own")
  }

  @Test
  func wordsBeingComposedAsTheAppQuitsAreWrittenAndWhatIsTypedAfterGoesOnInTheNote() async throws {
    let notes = try await NotesOnAMac()
    let id = try await notes.note("A")
    let editor = try await notes.screen().editor(showing: "A")
    editor.compose("ㄅㄆ", at: 1)

    let quit = try #require(
      notes.model.finishWritingBeforeQuit(), "the quit goes on over the words")
    #expect(!editor.hasMarkedText())
    await quit.value
    #expect(try await notes.text(of: id) == "Aㄅㄆ")
    editor.type("c")
    await notes.model.settled()
    #expect(try await notes.store.notes().map(\.text) == ["Aㄅㄆc"])
  }

  /// The window is never the key one, and has a first responder all the same.
  @Test
  func newNoteOverAnOpenEmptyNoteGivesItsEditorTheFocus() async throws {
    let notes = try await NotesOnAMac()
    let id = try await notes.note("")
    let screen = try notes.screen()
    let editor = try await screen.editor(showing: "")
    try await waitUntil("the focus of a note just made") { screen.window.firstResponder === editor }
    try #require(screen.window.makeFirstResponder(nil))

    await notes.model.act { await notes.model.openNewNote() }.value
    try await waitUntil("the focus") {
      screen.layOut()
      return screen.window.firstResponder === editor
    }
    #expect(notes.model.selectedNoteID == id)
  }

  @Test
  func aPasteOfColouredBoldTextComesInPlain() async throws {
    let notes = try await NotesOnAMac()
    let id = try await notes.note("A")
    let editor = try await notes.screen().editor(showing: "A")
    editor.setSelectedRange(NSRange(location: 1, length: 0))
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("notes-test-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let styled = NSAttributedString(
      string: " bold",
      attributes: [.font: NSFont.boldSystemFont(ofSize: 40), .foregroundColor: NSColor.red])
    pasteboard.clearContents()
    try #require(pasteboard.writeObjects([styled]))
    try #require(pasteboard.types?.contains(.rtf) == true, "the pasteboard holds plain text alone")

    #expect(editor.readSelection(from: pasteboard))
    #expect(editor.string == "A bold")
    let pasted = editor.attributedString().fontAttributes(in: NSRange(location: 1, length: 5))
    #expect(pasted[.font] as? NSFont == .preferredFont(forTextStyle: .body))
    #expect(pasted[.foregroundColor] as? NSColor != .red)
    await notes.model.settled()
    #expect(try await notes.text(of: id) == "A bold")
  }

  @Test
  func quotesAndDashesAreNotTurnedIntoOthersWhateverTheSystemsSettingsSay() async throws {
    let notes = try await NotesOnAMac()
    _ = try await notes.note("A")
    let editor = try await notes.screen().editor(showing: "A")
    #expect(!editor.isAutomaticQuoteSubstitutionEnabled)
    #expect(!editor.isAutomaticDashSubstitutionEnabled)
  }
}
