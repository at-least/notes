import NotesSync
import SwiftUI

/// The note list (newest first, local search, New Note, swipe to delete)
/// and the plain-text Markdown editor (PLAN.md, App).
struct ContentView: View {
    let model: AppModel
    @State private var showsSettings = false

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(
                get: { model.selectedNoteID },
                set: { model.selectedNoteID = $0 }
            )) {
                ForEach(model.visibleNotes) { note in
                    NoteRowView(note: note)
                }
                .onDelete { model.deleteNote(at: $0) }
            }
            .searchable(text: Binding(
                get: { model.searchQuery },
                set: { model.searchQuery = $0 }
            ))
            .refreshable { await model.syncNow() }
            .navigationTitle("Notes")
            .toolbar {
                ToolbarItem {
                    Button("New Note") { model.createNote() }
                }
                ToolbarItem {
                    Button {
                        showsSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
                ToolbarItem(placement: .status) {
                    if let status = model.statusText {
                        Text(status)
                    }
                }
            }
        } detail: {
            if let note = model.selectedNote {
                NoteEditorView(note: note) { text in
                    model.textChanged(id: note.id, to: text)
                }
                .id(note.id)
                .toolbar {
                    ToolbarItem {
                        Button("Delete", role: .destructive) {
                            model.deleteSelected()
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "No Note Selected",
                    systemImage: "doc.text",
                    description: Text("Create a note or choose one from the list.")
                )
            }
        }
        .sheet(isPresented: $showsSettings) {
            SettingsSheet(model: model)
        }
    }
}

struct NoteRowView: View {
    let note: Note

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            Text(preview)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
    }

    /// The title is the note's first non-empty line (PLAN.md, Crypto).
    private var title: String {
        for line in note.text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return note.isDirty ? "New Note" : "Untitled"
    }

    private var preview: String {
        let lines = note.text.split(whereSeparator: \.isNewline)
        let body = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespaces) : ""
        if body.isEmpty {
            return Date(timeIntervalSince1970: Double(note.updatedAt) / 1000).formatted(.relative(presentation: .named))
        }
        return body
    }
}
