import NotesSync
import SwiftUI

/// v1 edits Markdown as plain text (PLAN.md, App). Every change goes to the
/// store immediately; the parent keeps the store as the single truth.
struct NoteEditorView: View {
    let note: Note
    let onTextChange: (String) -> Void
    @State private var text: String

    init(note: Note, onTextChange: @escaping (String) -> Void) {
        self.note = note
        self.onTextChange = onTextChange
        _text = State(initialValue: note.text)
    }

    var body: some View {
        TextEditor(text: $text)
            .onChange(of: text) { _, newValue in
                onTextChange(newValue)
            }
            .padding(8)
    }
}
