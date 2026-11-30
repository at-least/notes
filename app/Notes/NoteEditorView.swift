import NotesSync
import SwiftUI

/// A brand-new note is dirty and empty and takes focus; a clean empty note
/// came from another device and must not — unless the New Note press reused
/// it and asked for the focus itself (`wantsAutofocus`).
struct NoteEditorView: View {
    let note: Note
    let showsPreview: Bool
    /// The New Note press's focus request for a reused empty note.
    let wantsAutofocus: Bool
    let onTextChange: (String) -> Void
    @State private var text: String
    @FocusState private var isTextFocused: Bool

    init(
        note: Note, text: String, showsPreview: Bool, wantsAutofocus: Bool,
        onTextChange: @escaping (String) -> Void
    ) {
        self.note = note
        self.showsPreview = showsPreview
        self.wantsAutofocus = wantsAutofocus
        self.onTextChange = onTextChange
        _text = State(initialValue: text)
    }

    var body: some View {
        Group {
            if showsPreview {
                MarkdownPreview(text: text)
            } else {
                editor
            }
        }
        .onChange(of: text) { _, newValue in
            onTextChange(newValue)
        }
    }

    @ViewBuilder
    private var editor: some View {
        #if os(iOS)
            MarkdownEditor(
                text: $text, isFocused: $isTextFocused,
                wantsFocus: wantsAutofocus || (note.isDirty && text.isEmpty)
            )
            .padding(16)
        #else
            TextEditor(text: $text)
                .focused($isTextFocused)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .padding(16)
                .onAppear {
                    if wantsAutofocus || (note.isDirty && text.isEmpty) {
                        isTextFocused = true
                    }
                }
        #endif
    }
}

/// The rendered form of a note's Markdown: inline syntax (`**bold**`,
/// `*italic*`, `` `code` ``, `[text](url)`) goes through AttributedString's
/// inline parser; a `#`–`###` heading prefix styles its whole line, loses its
/// markers, and gets space above and below.
///
/// Anything the inline parser does
/// not know (lists, fences) stays literal, so the preview never lies about
/// what the editor holds.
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
    private var lines: [(styled: AttributedString, isHeading: Bool)] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map {
            Self.line(String($0))
        }
    }

    private static func line(_ line: String) -> (styled: AttributedString, isHeading: Bool) {
        var styled =
            (try? AttributedString(
                markdown: line,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            )) ?? AttributedString(line)
        let markers = line.prefix(while: { $0 == "#" })
        var isHeading = false
        if (1...3).contains(markers.count), line.dropFirst(markers.count).hasPrefix(" ") {
            styled.removeSubrange(
                styled.startIndex..<styled.index(styled.startIndex, offsetByCharacters: markers.count + 1))
            // Size alone leaves a heading weaker than the text around it;
            // the weight is what makes the line scan as a heading.
            let fonts: [Font] = [.title.weight(.bold), .title2.weight(.bold), .title3.weight(.semibold)]
            styled.font = fonts[markers.count - 1]
            isHeading = true
        }
        // A blank line keeps its height: an empty Text would collapse to zero.
        if styled.characters.isEmpty {
            styled = AttributedString(" ")
        }
        return (styled, isHeading)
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
                textView.text = text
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

            /// The heading button's contract is at toggleHeading.
            func makeToolbar() -> UIView {
                let stack = UIStackView(arrangedSubviews: [
                    makeTextButton("#", identifier: "Markdown Heading", label: "Heading") { self.toggleHeading() },
                    makeSymbolButton("bold", identifier: "Markdown Bold", label: "Bold") {
                        self.wrap(before: "**", after: "**")
                    },
                    makeSymbolButton("italic", identifier: "Markdown Italic", label: "Italic") {
                        self.wrap(before: "*", after: "*")
                    },
                    makeSymbolButton("chevron.left.forwardslash.chevron.right", identifier: "Markdown Code", label: "Code") {
                        self.wrap(before: "`", after: "`")
                    },
                    makeSymbolButton("link", identifier: "Markdown Link", label: "Link") { self.makeLink() },
                    makeSymbolButton("list.bullet", identifier: "Markdown List", label: "List") { self.prefixLine("- ") },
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
                // shorter label, the one Apple's own markup bar uses.
                button.accessibilityLabel = label
                button.addAction(UIAction { _ in action() }, for: .touchUpInside)
                return button
            }

            /// Setting textView.text resets the selection: `selection` always goes last.
            private func apply(_ newText: String, selection: NSRange) {
                guard let textView else { return }
                textView.text = newText
                parent.text = newText
                textView.selectedRange = selection
            }

            /// Wraps the selection in `before`…`after`; with an empty selection
            /// the markers land at the caret and the caret moves between them.
            private func wrap(before: String, after: String) {
                guard let textView else { return }
                let nsText = textView.text as NSString
                let range = textView.selectedRange
                let selected = nsText.substring(with: range)
                let newText = nsText.replacingCharacters(in: range, with: before + selected + after)
                let inner = (before as NSString).length
                apply(newText, selection: NSRange(location: range.location + inner, length: (selected as NSString).length))
            }

            private func startOfLine(at location: Int, in text: NSString) -> Int {
                var start = location
                while start > 0, text.character(at: start - 1) != 0x0A {
                    start -= 1
                }
                return start
            }

            /// Puts `prefix` at the start of the line the caret sits on and keeps
            /// the selection covering the text it covered.
            private func prefixLine(_ prefix: String) {
                guard let textView else { return }
                let nsText = textView.text as NSString
                let range = textView.selectedRange
                let lineStart = startOfLine(at: range.location, in: nsText)
                let newText = nsText.replacingCharacters(
                    in: NSRange(location: lineStart, length: 0),
                    with: prefix
                )
                let shift = (prefix as NSString).length
                apply(newText, selection: NSRange(location: range.location + shift, length: range.length))
            }

            /// A plain line gains `### `, a `### ` line loses it, and
            /// `# `/`## ` normalize to `### ` — so repeated taps can never
            /// stack markers into a broken heading.
            private func toggleHeading() {
                guard let textView else { return }
                let nsText = textView.text as NSString
                let range = textView.selectedRange
                let lineStart = startOfLine(at: range.location, in: nsText)
                let line = nsText.substring(from: lineStart)
                    .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)[0]
                let hashes = line.prefix(while: { $0 == "#" }).count
                let isHeading = hashes > 0 && line.dropFirst(hashes).hasPrefix(" ")
                let markerLength = isHeading ? hashes + 1 : 0
                let replacement = isHeading && hashes == 3 ? "" : "### "
                let newText = (nsText.substring(to: lineStart) as NSString)
                    .appending(replacement)
                    .appending(nsText.substring(from: lineStart + markerLength))
                let shift = (replacement as NSString).length - markerLength
                let location = max(lineStart, range.location + shift)
                apply(newText, selection: NSRange(location: location, length: range.length))
            }

            /// Selected text becomes the label and the selection moves onto
            /// `url` to type over; with nothing selected `[text](url)` lands
            /// at the caret with `text` selected.
            private func makeLink() {
                guard let textView else { return }
                let nsText = textView.text as NSString
                let range = textView.selectedRange
                let selected = nsText.substring(with: range)
                if selected.isEmpty {
                    apply(
                        nsText.replacingCharacters(in: range, with: "[text](url)"),
                        selection: NSRange(location: range.location + 1, length: 4)
                    )
                } else {
                    apply(
                        nsText.replacingCharacters(in: range, with: "[\(selected)](url)"),
                        selection: NSRange(location: range.location + (selected as NSString).length + 2, length: 3)
                    )
                }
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
