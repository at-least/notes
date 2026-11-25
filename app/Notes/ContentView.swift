import NotesSync
import SwiftUI

struct ContentView: View {
    let model: AppModel
    @State private var showsSettings = false
    @State private var showsDeleteConfirmation = false
    @State private var showsLockSheet = false

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.selectedNoteID) {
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
            .searchable(text: $model.searchQuery)
            .refreshable { await model.syncNow() }
            .navigationTitle("Notes")
            .safeAreaInset(edge: .bottom) {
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
                Group {
                    if note.isLocked, model.unlockedNotes[note.id] == nil {
                        LockedNoteDetailView(note: note, model: model)
                    } else {
                        NoteEditorView(note: note, text: model.editorText(for: note)) { text in
                            model.textChanged(id: note.id, to: text)
                        }
                    }
                }
                .id(note.id)
                .toolbar {
                    ToolbarItem {
                        Button("Delete", role: .destructive) {
                            showsDeleteConfirmation = true
                        }
                    }
                    // Lock is only for a note whose plaintext is available:
                    // an unlocked one, or a locked one the session has open.
                    if !note.isLocked || model.unlockedNotes[note.id] != nil {
                        ToolbarItem {
                            Button {
                                showsLockSheet = true
                            } label: {
                                Label("Lock", systemImage: "lock.fill")
                            }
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
        .sheet(isPresented: $showsLockSheet) {
            LockNoteSheet(model: model, noteID: model.selectedNoteID ?? "")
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
            // A never-uploaded note is only removed locally: the message is
            // approximate for it.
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
        if note.isLocked {
            // No preview line: the row holds no plaintext to show.
            Label("Locked Note", systemImage: "lock.fill")
                .padding(.vertical, 2)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(preview)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.vertical, 2)
        }
    }

    private var lines: [Substring] {
        // Only reached for an unlocked row; a locked one shows the lock.
        guard let text = note.text else { return [] }
        return text.split(whereSeparator: \.isNewline)
    }

    private var title: String {
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return "New Note"
    }

    private var preview: String {
        let body = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespaces) : ""
        if body.isEmpty {
            return Date(timeIntervalSince1970: Double(note.updatedAt) / 1000).formatted(.relative(presentation: .named))
        }
        return body
    }
}

/// A locked note the session has not opened: no plaintext exists to show,
/// so the detail is the password prompt instead of the editor.
struct LockedNoteDetailView: View {
    let note: Note
    let model: AppModel
    @State private var password = ""
    @State private var errorMessage: String?
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Locked Note", systemImage: "lock.fill")
                .font(.title2)
            Text("This note is locked. Enter your account password to read it.")
            SecureField("Password", text: $password)
                .focused($passwordFocused)
                .onSubmit {
                    unlock()
                }
            ActionStatus(error: errorMessage, isWorking: model.isWorking)
            Button("Unlock") {
                unlock()
            }
            .disabled(password.isEmpty || model.isWorking)
        }
        .padding(32)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            passwordFocused = true
        }
    }

    private func unlock() {
        guard !password.isEmpty, !model.isWorking else { return }
        Task {
            if let error = await model.unlockNote(id: note.id, password: password) {
                errorMessage = error
            }
            // On success the session copy appears and the detail flips to
            // the editor; nothing to dismiss.
        }
    }
}

/// The Lock toolbar item's password prompt: one field, the account password.
struct LockNoteSheet: View {
    let model: AppModel
    let noteID: String
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var errorMessage: String?
    @FocusState private var passwordFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text(
                    "Enter your account password to lock this note. A locked note keeps its text only in memory while it is open."
                )
                SecureField("Password", text: $password)
                    .focused($passwordFocused)
                    .onSubmit {
                        lock()
                    }
                ActionStatus(error: errorMessage, isWorking: model.isWorking)
                Button("Lock Note") {
                    lock()
                }
                .disabled(password.isEmpty || model.isWorking)
            }
            .padding(24)
            .frame(maxWidth: 480, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Lock Note")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                passwordFocused = true
            }
        }
        .presentationDetents([.medium])
    }

    private func lock() {
        guard !password.isEmpty, !model.isWorking else { return }
        Task {
            if let error = await model.lockNote(id: noteID, password: password) {
                errorMessage = error
            } else {
                dismiss()
            }
        }
    }
}
