import NotesLog
import NotesSync
import SwiftUI

/// Called for each edit with the text the editor held before it and the text it holds now.
typealias EditHandler = (_ shown: String, _ text: String) -> Void

struct NoteEditorView: View {
  let note: Note
  let showsPreview: Bool
  /// The number of the last New Note press that asked this note's editor for the focus.
  let focusRequest: UInt?
  let text: String
  let onEdit: EditHandler
  /// Called with each editor made.
  let onMake: (any ComposingEditor) -> Void

  /// An empty note with nothing to go up came from another device and takes no focus.
  private var isBrandNew: Bool {
    note.isWaiting && text.isEmpty
  }

  var body: some View {
    Group {
      if showsPreview {
        MarkdownPreview(text: text)
      } else {
        editor
      }
    }
  }

  private var editor: some View {
    MarkdownEditor(
      text: text, onEdit: onEdit, onMake: onMake, focusesOnAppear: isBrandNew,
      focusRequest: focusRequest
    )
    #if os(macOS)
      // An NSTextView starts its first line 5 pt in and 1 pt up (measured 2026-12-22).
      .padding(.leading, -5)
      .padding(.top, 1)
      .frame(maxWidth: 640)
      .frame(maxWidth: .infinity)
    #endif
    .padding(16)
  }
}

struct MarkdownPreview: View {
  let text: String
  var render: @MainActor (String) -> Markdown.Rendered = { Markdown.render(line: $0) }
  /// Made as each text comes, not as the body reads them, which it does once for each line.
  @State private var lines: [Markdown.Rendered] = []

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        ForEach(lines.indices, id: \.self) { index in
          let line = lines[index]
          Text(line.styled)
            .padding(.vertical, line.isHeading ? 6 : 0)
        }
      }
      .textSelection(.enabled)
      #if os(iOS)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
      #else
        .frame(maxWidth: 640, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(16)
      #endif
    }
    .onChange(of: text, initial: true) {
      lines = Markdown.lines(of: text).map(render)
    }
  }
}

#if os(iOS)
  /// UITextView, not TextEditor: on the iOS 27.2 simulator SwiftUI's keyboard toolbar swallowed taps on one of its
  /// buttons, TextEditor's selection binding raced its text update so the caret landed in the wrong place, and its
  /// accessibility tree reported "Invalid frame dimension" (eight UI-test runs).
  private struct MarkdownEditor: UIViewRepresentable {
    var text: String
    var onEdit: EditHandler
    var onMake: (any ComposingEditor) -> Void
    /// Waits for the window: becomeFirstResponder on a view outside a window fails silently (iPhone SE: the
    /// keyboard never came up after New Note), and a FocusState write from onAppear races the window join.
    var focusesOnAppear: Bool
    /// Read in updateUIView: a press over the note already shown makes no new view.
    var focusRequest: UInt?

    func makeUIView(context: Context) -> UITextView {
      let textView = FocusTextView()
      textView.delegate = context.coordinator
      textView.font = .preferredFont(forTextStyle: .body)
      textView.backgroundColor = nil
      textView.textContainerInset = .zero
      textView.textContainer.lineFragmentPadding = 0
      // Markdown's quotes and dashes are kept as they were typed: a curly quote or a long dash is another character.
      textView.smartQuotesType = .no
      textView.smartDashesType = .no
      textView.inputAccessoryView = context.coordinator.makeToolbar()
      context.coordinator.textView = textView
      onMake(context.coordinator)
      if focusesOnAppear {
        context.coordinator.isAutofocusPending = true
      }
      textView.onWindowArrival = { [weak coordinator = context.coordinator] in
        coordinator?.requestAutofocus()
      }
      return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
      context.coordinator.parent = self
      if !textView.text.isSameText(as: text) {
        textView.text = text
        textView.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        // Its undos are of edits of the text replaced: one takes away what stands at its place now
        textView.undoManager?.removeAllActions()
      }
      context.coordinator.exchangedText = text
      if focusRequest != context.coordinator.answeredRequest {
        context.coordinator.answeredRequest = focusRequest
        if focusRequest != nil {
          context.coordinator.isAutofocusPending = true
          context.coordinator.requestAutofocus()
        }
      }
      // SwiftUI's disabled takes the keyboard away and leaves the view editable (iOS 27.2 simulator, 2026-12-23).
      textView.isEditable = context.environment.isEnabled
    }

    func makeCoordinator() -> Coordinator {
      Coordinator(self)
    }

    final class Coordinator: NSObject, UITextViewDelegate, ComposingEditor {
      var parent: MarkdownEditor
      weak var textView: UITextView?
      /// The text the view was last given, or gave: none while it is new.
      var exchangedText = ""
      var isAutofocusPending = false
      var answeredRequest: UInt?

      init(_ parent: MarkdownEditor) {
        self.parent = parent
      }

      func requestAutofocus() {
        guard isAutofocusPending, let textView, textView.window != nil,
          !textView.isFirstResponder
        else { return }
        if textView.becomeFirstResponder() {
          isAutofocusPending = false
        }
      }

      func textViewDidChange(_ textView: UITextView) {
        let shown = exchangedText
        exchangedText = textView.text
        parent.onEdit(shown, textView.text)
      }

      /// A UITextView hands the words over as they are composed: this leaves none to change after it.
      func finishComposing() {
        guard let textView, textView.markedTextRange != nil else { return }
        textView.unmarkText()
      }

      func makeToolbar() -> UIView {
        MarkdownBar.make { [weak self] tool in self?.transform(tool) }
      }

      /// As typed over what the press changes, and not set as the view's text: that leaves the undos of the text before,
      /// which then take away what stands at their places now. The view hands the text over as for a key, and moves the
      /// selection, which so goes last.
      private func apply(_ edited: Markdown.Edited) {
        guard let textView,
          let start = textView.position(
            from: textView.beginningOfDocument, offset: edited.replaced.location),
          let end = textView.position(from: start, offset: edited.replaced.length),
          let replaced = textView.textRange(from: start, to: end)
        else { return }
        textView.replace(replaced, withText: edited.replacement)
        textView.selectedRange = edited.selection
      }

      private func transform(_ tool: Markdown.Tool) {
        guard let textView else { return }
        apply(Markdown.apply(tool, text: textView.text, selection: textView.selectedRange))
      }
    }
  }

  /// The keyboard's Markdown buttons.
  @MainActor
  enum MarkdownBar {
    static func make(_ apply: @escaping @MainActor (Markdown.Tool) -> Void) -> UIView {
      let stack = UIStackView(arrangedSubviews: [
        symbolButton("number", identifier: "Markdown Heading", label: "Heading") {
          apply(.heading)
        },
        symbolButton("bold", identifier: "Markdown Bold", label: "Bold") { apply(.bold) },
        symbolButton("italic", identifier: "Markdown Italic", label: "Italic") { apply(.italic) },
        symbolButton(
          "chevron.left.forwardslash.chevron.right", identifier: "Markdown Code", label: "Code"
        ) {
          apply(.code)
        },
        symbolButton("link", identifier: "Markdown Link", label: "Link") { apply(.link) },
        symbolButton("list.bullet", identifier: "Markdown List", label: "List") { apply(.list) },
      ])
      stack.axis = .horizontal
      stack.distribution = .fillEqually
      // The keyboard sizes the accessory from its frame plus this mask; constraints alone left the bar at
      // zero size (iOS 27.2 simulator).
      let bar = UIView(frame: CGRect(x: 0, y: 0, width: 402, height: 44))
      bar.autoresizingMask = .flexibleWidth
      // Formatting glyphs, not actions: the accent would read as a row of links.
      bar.tintColor = .label
      bar.addSubview(stack)
      stack.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        stack.topAnchor.constraint(equalTo: bar.topAnchor),
        stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
        stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
        stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
        bar.heightAnchor.constraint(equalToConstant: 44),
      ])
      return bar
    }

    private static func symbolButton(
      _ systemName: String, identifier: String, label: String,
      action: @escaping @MainActor () -> Void
    ) -> UIButton {
      let button = UIButton(type: .system)
      button.setImage(UIImage(systemName: systemName), for: .normal)
      button.accessibilityIdentifier = identifier
      button.accessibilityLabel = label
      button.addAction(UIAction { _ in action() }, for: .touchUpInside)
      return button
    }
  }

  private final class FocusTextView: UITextView {
    var onWindowArrival: (() -> Void)?

    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window != nil {
        onWindowArrival?()
      }
    }
  }
#endif

#if os(macOS)
  /// NSTextView, not TextEditor: SwiftUI's `disabled` leaves TextEditor's text view taking keys, and a TextEditor offers
  /// no other way to hold it (macOS 27.2, measured 2026-12-22).
  struct MarkdownEditor: NSViewRepresentable {
    var text: String
    var onEdit: EditHandler
    var onMake: (any ComposingEditor) -> Void
    var focusesOnAppear: Bool
    /// Read in updateNSView: a press over the note already shown makes no new view.
    var focusRequest: UInt?

    func makeNSView(context: Context) -> NSScrollView {
      let scrollView = FocusTextView.scrollableTextView()
      let textView = Self.textView(of: scrollView)
      textView.delegate = context.coordinator
      context.coordinator.textView = textView
      textView.onComposingCancelled = { [weak coordinator = context.coordinator] in
        coordinator?.showTheNotesText()
      }
      onMake(context.coordinator)
      textView.font = .preferredFont(forTextStyle: .body)
      textView.allowsUndo = true
      // Markdown's quotes and dashes are kept as they were typed: a curly quote or a long dash is another character.
      textView.isAutomaticQuoteSubstitutionEnabled = false
      textView.isAutomaticDashSubstitutionEnabled = false
      if focusesOnAppear {
        textView.takeFocus()
      }
      return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
      let textView = Self.textView(of: scrollView)
      context.coordinator.parent = self
      context.coordinator.showTheNotesText()
      if focusRequest != context.coordinator.answeredRequest {
        context.coordinator.answeredRequest = focusRequest
        if focusRequest != nil {
          textView.takeFocus()
        }
      }
      // After the text: a hold ends an input method's composing, whose characters then come through textDidChange.
      textView.isEditable = context.environment.isEnabled
    }

    func makeCoordinator() -> Coordinator {
      Coordinator(self)
    }

    private static func textView(of scrollView: NSScrollView) -> FocusTextView {
      guard let textView = scrollView.documentView as? FocusTextView else {
        stopTheProgram(
          "FocusTextView.scrollableTextView() made a \(typeOf: scrollView.documentView), not a FocusTextView"
        )
      }
      return textView
    }

    final class Coordinator: NSObject, NSTextViewDelegate, ComposingEditor {
      var parent: MarkdownEditor
      weak var textView: FocusTextView?
      /// The text the view was last given, or gave: none while it is new. The view's own string is another while an
      /// input method composes, as textDidChange is called for the finished characters alone: compared with it, each
      /// update would end the composing.
      var exchangedText = ""
      var answeredRequest: UInt?

      init(_ parent: MarkdownEditor) {
        self.parent = parent
      }

      /// Gives the view the note's text where it has another, once no input method composes in it: its words would go
      /// with the text replaced. They come as an edit of the text shown (textDidChange), and both texts are kept.
      func showTheNotesText() {
        guard let textView, !parent.text.isSameText(as: exchangedText), !textView.hasMarkedText()
        else { return }
        exchangedText = parent.text
        textView.string = parent.text
        textView.setSelectedRange(
          NSRange(location: (parent.text as NSString).length, length: 0))
        // Its undos are of edits of the text replaced: one lands at a wrong place, or past the end.
        textView.history.removeAllActions()
      }

      func textDidChange(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView else { return }
        // A composing that ended with nothing typed
        guard !textView.string.isSameText(as: exchangedText) else { return showTheNotesText() }
        let shown = exchangedText
        exchangedText = textView.string
        // Until the next update brings it: the text before the edit is not the note's any more
        parent.text = textView.string
        parent.onEdit(shown, textView.string)
      }

      /// The view is asked itself: one that gives up the focus keeps its text marked, and textDidChange is not called
      /// for it (macOS 27.3, 2026-12-23). The input method is then told that nothing is left to finish.
      func finishComposing() {
        guard let textView, textView.hasMarkedText() else { return }
        textView.unmarkText()
        textView.inputContext?.discardMarkedText()
      }
    }
  }

  final class FocusTextView: NSTextView {
    /// Called as an input method takes back the words it composed, where the delegate hears nothing (macOS 27.3,
    /// 2026-12-23).
    var onComposingCancelled: (() -> Void)?
    private var isUnmarking = false

    override func setMarkedText(
      _ string: Any, selectedRange: NSRange, replacementRange: NSRange
    ) {
      super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
      if !isUnmarking, !hasMarkedText() { onComposingCancelled?() }
    }

    /// It takes the words out by a setMarkedText of its own and puts them in again as typed.
    override func unmarkText() {
      isUnmarking = true
      super.unmarkText()
      isUnmarking = false
    }

    private var isFocusAsked = false

    /// A view outside a window cannot have the focus: it is taken once the view is in one.
    func takeFocus() {
      isFocusAsked = true
      takeAskedFocus()
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      takeAskedFocus()
    }

    private func takeAskedFocus() {
      // AppKit clears it as the view leaves its window, so it is never one that is gone.
      guard isFocusAsked, let window = unsafe window else { return }
      isFocusAsked = false
      window.makeFirstResponder(self)
    }

    /// Its own, and undone here alone. The window's is undone wherever the focus is: of a text view that is held, that
    /// takes the edit off the history and leaves the text.
    let history = UndoManager()

    override var undoManager: UndoManager? { history }

    // AppKit changes the text for an undo and a redo and does not always tell the delegate: a text view with TextKit 2, as
    // this one is made, hears of neither, and one with TextKit 1 of both (macOS 27.3, 2026-12-25). Untold, the note would
    // keep the text of before. Told twice, the delegate finds the text that it has.
    @objc func undo(_ sender: Any?) {
      history.undo()
      didChangeText()
    }

    @objc func redo(_ sender: Any?) {
      history.redo()
      didChangeText()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
      switch item.action {
      case #selector(undo(_:)):
        isEditable && history.canUndo
      case #selector(redo(_:)):
        isEditable && history.canRedo
      default:
        super.validateUserInterfaceItem(item)
      }
    }
  }
#endif
