import NotesSync
import SwiftUI

/// The note list (newest first, local search, New Note, swipe to delete)
/// and the plain-text Markdown editor (PLAN.md, App).
struct ContentView: View {
    let model: AppModel
    @State private var showsSettings = false
    @State private var showsDeleteConfirmation = false

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(
                get: { model.selectedNoteID },
                set: { model.selectedNoteID = $0 }
            )) {
                if model.visibleNotes.isEmpty {
                    if model.searchQuery.isEmpty {
                        ContentUnavailableView(
                            "No Notes",
                            systemImage: "square.and.pencil",
                            description: Text("Tap the new-note button to write your first one.")
                        )
                    } else {
                        ContentUnavailableView.search
                    }
                } else {
                    ForEach(model.visibleNotes) { note in
                        NoteRowView(note: note)
                    }
                    .onDelete { model.deleteNote(at: $0) }
                }
            }
            .searchable(text: Binding(
                get: { model.searchQuery },
                set: { model.searchQuery = $0 }
            ))
            .refreshable { await model.syncNow() }
            .navigationTitle("Notes")
            .safeAreaInset(edge: .bottom) {
                // Attention only: a healthy sync shows nothing here.
                if let attention = model.attentionText {
                    Text(attention)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.vertical, 6)
                        .background(.bar)
                }
            }
            #if os(iOS)
            .toolbar { appToolbar }
            #endif
        } detail: {
            if let note = model.selectedNote {
                NoteEditorView(note: note) { text in
                    model.textChanged(id: note.id, to: text)
                }
                .id(note.id)
                .toolbar {
                    ToolbarItem {
                        Button("Delete", role: .destructive) {
                            showsDeleteConfirmation = true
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
        // Where the toolbar lives is a measured platform difference. macOS
        // 27.2 parks items attached to the sidebar's List in the ">>" overflow
        // menu at every window width, so they go on the split view itself.
        // iOS (iPhone, compact width) shows nothing for a toolbar on the
        // split view before a note is selected, so there they stay on the
        // List. Both measured 2026-11-25.
        #if os(macOS)
        .toolbar { appToolbar }
        #endif
        .sheet(isPresented: $showsSettings) {
            SettingsSheet(model: model)
        }
        .confirmationDialog(
            "Delete Note?",
            isPresented: $showsDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                model.deleteSelected()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            // A never-uploaded note is only removed locally (PLAN.md, Editing);
            // every other deletion marks the note and syncs.
            Text("This note is marked deleted and syncs to every device.")
        }
    }

    @ToolbarContentBuilder
    private var appToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                model.createNote()
            } label: {
                Label("New Note", systemImage: "square.and.pencil")
            }
            .keyboardShortcut("n", modifiers: .command)
        }
        ToolbarItem {
            Button {
                showsSettings = true
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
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
        return "New Note"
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
