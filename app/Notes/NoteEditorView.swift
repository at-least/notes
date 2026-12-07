import NotesSync
import SwiftUI

struct NoteEditorView: View {
    let note: Note
    let showsPreview: Bool
    let focusesOnAppear: Bool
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
                text: text, isFocused: $isTextFocused,
                focusesOnAppear: focusesOnAppear || isBrandNew
            )
            .padding(16)
        #else
            // The body font, and its first line where the Preview's Text puts one: left to itself on this macOS, a
            // TextEditor shows Helvetica 12 and starts its first line 5 pt in and 1 pt up (measured 2026-12-06).
            TextEditor(text: text)
                .font(.body)
                .focused($isTextFocused)
                .padding(.leading, -5)
                .padding(.top, 1)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .padding(16)
                .onAppear {
                    if focusesOnAppear || isBrandNew {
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

        func makeUIView(context: Context) -> UITextView {
            let textView = FocusTextView()
            textView.delegate = context.coordinator
            textView.font = .preferredFont(forTextStyle: .body)
            textView.backgroundColor = nil
            // The Preview's first line starts at its frame's corner; UIKit's insets would start this one inside it.
            textView.textContainerInset = .zero
            textView.textContainer.lineFragmentPadding = 0
            textView.inputAccessoryView = context.coordinator.makeToolbar()
            context.coordinator.textView = textView
            if focusesOnAppear {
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
                textView.text = text
                textView.selectedRange = NSRange(location: (text as NSString).length, length: 0)
            }
            // Never resigns here: a resign raced the FocusState write-back and dismissed the keyboard mid-edit
            // (measured in the UI test).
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

            func makeToolbar() -> UIView {
                let stack = UIStackView(arrangedSubviews: [
                    makeSymbolButton("number", identifier: "Markdown Heading", label: "Heading") { self.transform(.heading) },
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
                // The keyboard sizes the accessory from its frame plus this mask; constraints alone left the bar at
                // zero size (iOS 27.2 simulator).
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

            private func makeSymbolButton(
                _ systemName: String, identifier: String, label: String, action: @escaping () -> Void
            ) -> UIButton {
                let button = UIButton(type: .system)
                button.setImage(UIImage(systemName: systemName), for: .normal)
                button.accessibilityIdentifier = identifier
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

            private func transform(_ tool: Markdown.Tool) {
                guard let textView else { return }
                apply(Markdown.apply(tool, text: textView.text, selection: textView.selectedRange))
            }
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
