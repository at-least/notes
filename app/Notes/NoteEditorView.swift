import NotesSync
import SwiftUI

struct NoteEditorView: View {
    let note: Note
    let onTextChange: (String) -> Void
    @State private var text: String
    @FocusState private var isTextFocused: Bool

    init(note: Note, onTextChange: @escaping (String) -> Void) {
        self.note = note
        self.onTextChange = onTextChange
        _text = State(initialValue: note.text)
    }

    var body: some View {
        TextEditor(text: $text)
            .focused($isTextFocused)
            .onChange(of: text) { _, newValue in
                onTextChange(newValue)
            }
            .onAppear {
                // A brand-new note is dirty and empty; a clean empty note came
                // from another device and must not grab focus.
                if note.isDirty && note.text.isEmpty {
                    isTextFocused = true
                }
            }
        #if os(macOS)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
            .padding([.top, .horizontal], 16)
        #else
            .padding(8)
        #endif
    }
}
