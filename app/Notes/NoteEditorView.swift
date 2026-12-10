import NotesSync
import SwiftUI

struct NoteEditorView: View {
    let note: Note
    let showsPreview: Bool
    /// The number of the last New Note press that asked this note's editor for the focus.
    let focusRequest: UInt?
    let text: Binding<String>
    @FocusState private var isTextFocused: Bool

    /// A clean empty note came from another device and takes no focus.
    private var isBrandNew: Bool {
        note.isDirty && text.wrappedValue.isEmpty
    }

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
                text: text, isFocused: $isTextFocused, focusesOnAppear: isBrandNew, focusRequest: focusRequest
            )
            .padding(16)
        #else
            // Left to itself on this macOS (measured 2026-12-06), a TextEditor shows Helvetica 12 and starts its first
            // line 5 pt in and 1 pt up.
            TextEditor(text: text)
                .font(.body)
                .focused($isTextFocused)
                .padding(.leading, -5)
                .padding(.top, 1)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .padding(16)
                .onAppear {
                    if focusRequest != nil || isBrandNew {
                        isTextFocused = true
                    }
                }
                // A press over the note already shown makes no new editor, so onAppear does not hear it.
                .onChange(of: focusRequest) {
                    if focusRequest != nil {
                        isTextFocused = true
                    }
                }
        #endif
    }
}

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

    private var lines: [Markdown.Rendered] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { Markdown.render(line: String($0)) }
    }
}

#if os(iOS)
    /// UITextView, not TextEditor: on the iOS 27.2 simulator SwiftUI's keyboard toolbar swallowed taps on one of its
    /// buttons, TextEditor's selection binding raced its text update so the caret landed in the wrong place, and its
    /// accessibility tree reported "Invalid frame dimension" (eight UI-test runs).
    private struct MarkdownEditor: UIViewRepresentable {
        @Binding var text: String
        var isFocused: FocusState<Bool>.Binding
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
            textView.inputAccessoryView = context.coordinator.makeToolbar()
            context.coordinator.textView = textView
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
            if textView.text != text {
                textView.text = text
                textView.selectedRange = NSRange(location: (text as NSString).length, length: 0)
            }
            // Never resigns here: a resign raced the FocusState write-back and dismissed the keyboard mid-edit
            // (measured 2026-11-25).
            if isFocused.wrappedValue, !textView.isFirstResponder {
                textView.becomeFirstResponder()
            }
            if focusRequest != context.coordinator.answeredRequest {
                context.coordinator.answeredRequest = focusRequest
                if focusRequest != nil {
                    context.coordinator.isAutofocusPending = true
                    context.coordinator.requestAutofocus()
                }
            }
        }

        func makeCoordinator() -> Coordinator {
            Coordinator(self)
        }

        final class Coordinator: NSObject, UITextViewDelegate {
            var parent: MarkdownEditor
            weak var textView: UITextView?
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
                parent.text = textView.text
            }

            func textViewDidBeginEditing(_ textView: UITextView) {
                parent.isFocused.wrappedValue = true
            }

            func textViewDidEndEditing(_ textView: UITextView) {
                parent.isFocused.wrappedValue = false
            }

            func makeToolbar() -> UIView {
                MarkdownBar.make { [weak self] tool in self?.transform(tool) }
            }

            /// Setting textView.text resets the selection: `selection` always goes last.
            private func apply(_ edited: Markdown.Edited) {
                guard let textView else { return }
                textView.text = edited.text
                parent.text = edited.text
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
                symbolButton("number", identifier: "Markdown Heading", label: "Heading") { apply(.heading) },
                symbolButton("bold", identifier: "Markdown Bold", label: "Bold") { apply(.bold) },
                symbolButton("italic", identifier: "Markdown Italic", label: "Italic") { apply(.italic) },
                symbolButton("chevron.left.forwardslash.chevron.right", identifier: "Markdown Code", label: "Code") {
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
            _ systemName: String, identifier: String, label: String, action: @escaping @MainActor () -> Void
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
