import NotesSync
import SwiftUI

/// The editor's text is the model's, which is the store's: a sync that
/// replaces a clean open note's text shows here at once, and a keystroke
/// writes the whole text back, never the old text over the pulled one (user
/// 2026-12-02).
///
/// A brand-new note is dirty and empty and takes focus; a clean empty note
/// came from another device and must not — unless the New Note press reused
/// it and asked for the focus itself (`wantsAutofocus`).
struct NoteEditorView: View {
    let note: Note
    let showsPreview: Bool
    /// The New Note press's focus request for a reused empty note.
    let wantsAutofocus: Bool
    /// The store's text for the note; its set is the save.
    let text: Binding<String>
    @FocusState private var isTextFocused: Bool

    var body: some View {
        Group {
            if showsPreview {
                MarkdownPreview(text: text.wrappedValue)
            } else {
                editor
            }
        }
    }

    @ViewBuilder
    private var editor: some View {
        #if os(iOS)
            MarkdownEditor(
                text: text, isFocused: $isTextFocused,
                wantsFocus: wantsAutofocus || (note.isDirty && text.wrappedValue.isEmpty)
            )
            .padding(16)
        #else
            TextEditor(text: text)
                .focused($isTextFocused)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .padding(16)
                .onAppear {
                    if wantsAutofocus || (note.isDirty && text.wrappedValue.isEmpty) {
                        isTextFocused = true
                    }
                }
        #endif
    }
}

/// The rendered form of a note's Markdown, one `Text` per line
/// (`Markdown.render`): inline syntax styled, `#`–`###` headings without
/// their markers, everything else literal.
private struct MarkdownPreview: View {
    let text: String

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
    }

    /// Each line of the text, parsed to its rendered form with its heading
    /// flag.
    ///
    /// - Complexity: O(n) in the text's length.
    private var lines: [Markdown.Rendered] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { Markdown.render(line: String($0)) }
    }
}

#if os(iOS)
    /// The iOS editor is UITextView, not TextEditor.
    ///
    /// Measured across eight
    /// UI-test runs on the iOS 27.2 simulator: SwiftUI's keyboard toolbar
    /// swallowed taps on one of its buttons outright (never fired, hittable or
    /// not), TextEditor's selection binding raced its text update so the caret
    /// landed in the wrong place, and its accessibility tree reported "Invalid
    /// frame dimension" throughout. UITextView gives selectedRange and
    /// inputAccessoryView without any of that.
    private struct MarkdownEditor: UIViewRepresentable {
        @Binding var text: String
        var isFocused: FocusState<Bool>.Binding
        /// Whether the editor should take focus when it can.
        ///
        /// The request must
        /// wait for the window arrival: becomeFirstResponder on a view outside
        /// the window fails silently (measured on an iPhone SE — the keyboard
        /// never came up after New Note), and a FocusState write from onAppear
        /// races both the window join and updateUIView's only call.
        var wantsFocus: Bool

        func makeUIView(context: Context) -> UITextView {
            let textView = FocusTextView()
            textView.delegate = context.coordinator
            textView.font = .preferredFont(forTextStyle: .body)
            textView.backgroundColor = nil
            textView.inputAccessoryView = context.coordinator.makeToolbar()
            context.coordinator.textView = textView
            if wantsFocus {
                context.coordinator.autofocusPending = true
            }
            textView.onWindowArrival = { [weak coordinator = context.coordinator] in
                coordinator?.requestAutofocus()
            }
            return textView
        }

        func updateUIView(_ textView: UITextView, context: Context) {
            context.coordinator.parent = self
            if textView.text != text {
                // The store's text moved under a clean editor (a pull): the
                // caret goes to its end. After the user's own keystroke the
                // two agree, so nothing is written and the caret stays.
                textView.text = text
                textView.selectedRange = NSRange(location: (text as NSString).length, length: 0)
            }
            // Only ever requests focus; never resigns from here. A resign
            // here raced the FocusState write-back and dismissed the keyboard
            // mid-edit (measured in the UI test).
            if isFocused.wrappedValue, !textView.isFirstResponder {
                textView.becomeFirstResponder()
            }
        }

        func makeCoordinator() -> Coordinator {
            Coordinator(self)
        }

        final class Coordinator: NSObject, UITextViewDelegate {
            var parent: MarkdownEditor
            weak var textView: UITextView?
            var autofocusPending = false

            init(_ parent: MarkdownEditor) {
                self.parent = parent
            }

            func requestAutofocus() {
                guard autofocusPending, let textView, textView.window != nil,
                    !textView.isFirstResponder
                else { return }
                if textView.becomeFirstResponder() {
                    autofocusPending = false
                }
            }

            func textViewDidChange(_ textView: UITextView) {
                parent.text = textView.text
            }

            func textViewDidBeginEditing(_ textView: UITextView) {
                parent.isFocused.wrappedValue = true
            }

            func textViewDidEndEditing(_ textView: UITextView) {
                parent.isFocused.wrappedValue = false
            }

            /// The six buttons, one per `Markdown.Tool` case.
            ///
            /// Each is one transformation, an edit like a keystroke.
            func makeToolbar() -> UIView {
                let stack = UIStackView(arrangedSubviews: [
                    makeTextButton("#", identifier: "Markdown Heading", label: "Heading") { self.transform(.heading) },
                    makeSymbolButton("bold", identifier: "Markdown Bold", label: "Bold") { self.transform(.bold) },
                    makeSymbolButton("italic", identifier: "Markdown Italic", label: "Italic") { self.transform(.italic) },
                    makeSymbolButton(
                        "chevron.left.forwardslash.chevron.right", identifier: "Markdown Code", label: "Code"
                    ) { self.transform(.code) },
                    makeSymbolButton("link", identifier: "Markdown Link", label: "Link") { self.transform(.link) },
                    makeSymbolButton("list.bullet", identifier: "Markdown List", label: "List") { self.transform(.list) },
                ])
                stack.axis = .horizontal
                stack.distribution = .fillEqually
                // The keyboard sizes the accessory from its frame plus this mask;
                // constraints alone left the bar at zero size (measured on the
                // iOS 27.2 simulator, see the struct comment).
                let bar = UIView(frame: CGRect(x: 0, y: 0, width: 402, height: 44))
                bar.autoresizingMask = .flexibleWidth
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

            private func makeTextButton(
                _ title: String, identifier: String, label: String, action: @escaping () -> Void
            ) -> UIButton {
                makeBarButton(identifier, label: label, action: action) {
                    $0.setTitle(title, for: .normal)
                }
            }

            private func makeSymbolButton(
                _ systemName: String, identifier: String, label: String, action: @escaping () -> Void
            ) -> UIButton {
                makeBarButton(identifier, label: label, action: action) {
                    $0.setImage(UIImage(systemName: systemName), for: .normal)
                }
            }

            private func makeBarButton(
                _ identifier: String, label: String, action: @escaping () -> Void, configure: (UIButton) -> Void
            ) -> UIButton {
                let button = UIButton(type: .system)
                configure(button)
                button.accessibilityIdentifier = identifier
                // The identifier is the UI tests' query; VoiceOver reads the
                // shorter label.
                button.accessibilityLabel = label
                button.addAction(UIAction { _ in action() }, for: .touchUpInside)
                return button
            }

            /// Setting textView.text resets the selection: `selection` always goes last.
            private func apply(_ edited: Markdown.Edited) {
                guard let textView else { return }
                textView.text = edited.text
                parent.text = edited.text
                textView.selectedRange = edited.selection
            }

            /// Reads the text view, decides in `Markdown.apply`, writes back.
            private func transform(_ tool: Markdown.Tool) {
                guard let textView else { return }
                apply(Markdown.apply(tool, text: textView.text, selection: textView.selectedRange))
            }
        }
    }

    /// A UITextView that reports when it joins a window: the one moment a
    /// pending focus request can actually succeed.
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
