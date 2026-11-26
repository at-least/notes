import NotesSync
import SwiftUI

struct ContentView: View {
    let model: AppModel
    @State private var showsSettings = false
    @State private var showsDeleteConfirmation = false
    @State private var pendingDeletion: IndexSet?
    @State private var showsLockSheet = false
    @State private var showsPreview = false

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.selectedNoteID) {
                if model.visibleNotes.isEmpty {
                    if model.searchQuery.isEmpty {
                        ContentUnavailableView(
                            "No Notes",
                            systemImage: "square.and.pencil",
                            description: Text("Write your first note with the New Note button.")
                        )
                    } else {
                        ContentUnavailableView.search
                    }
                } else {
                    ForEach(model.visibleNotes) { note in
                        NoteRowView(note: note)
                    }
                    .onDelete {
                        pendingDeletion = $0
                        showsDeleteConfirmation = true
                    }
                }
            }
            .searchable(text: $model.searchQuery)
            .refreshable { await model.syncNow() }
            .navigationTitle("Notes")
            .safeAreaInset(edge: .bottom) {
                if let attention = model.attentionText {
                    HStack {
                        Text(attention)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Sync Now") {
                            Task { await model.syncNow() }
                        }
                    }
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
                    if note.isLocked, !model.isOpen(note.id) {
                        LockedNoteDetailView(note: note, model: model)
                    } else {
                        NoteEditorView(note: note, text: model.editorText(for: note), showsPreview: showsPreview) { text in
                            model.textChanged(id: note.id, to: text)
                        }
                    }
                }
                .id(note.id)
                .onChange(of: note.id) {
                    showsPreview = false
                }
                .toolbar {
                    ToolbarItem {
                        Button {
                            showsPreview.toggle()
                        } label: {
                            Label(
                                showsPreview ? "Edit" : "Preview",
                                systemImage: showsPreview ? "pencil" : "eye"
                            )
                        }
                    }
                    ToolbarItem {
                        Button("Delete", role: .destructive) {
                            showsDeleteConfirmation = true
                        }
                        .keyboardShortcut(.delete, modifiers: .command)
                    }
                    // Lock is only for a note whose plaintext is available:
                    // an unlocked one, or a locked one the session has open.
                    if !note.isLocked || model.isOpen(note.id) {
                        ToolbarItem {
                            Button {
                                // The session copy is open: relock it without
                                // asking for the password again.
                                if model.isOpen(note.id) {
                                    Task { await model.relockOpenNote(id: note.id) }
                                } else {
                                    showsLockSheet = true
                                }
                            } label: {
                                Label("Lock", systemImage: "lock.fill")
                            }
                            .keyboardShortcut("l", modifiers: .command)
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
        // List.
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
                if let pendingDeletion {
                    model.deleteNote(at: pendingDeletion)
                } else {
                    model.deleteSelected()
                }
                pendingDeletion = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This note will be deleted on all your devices.")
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
        // The gear is iOS-only: macOS opens Settings from the app menu
        // ("Settings… ⌘,", NotesApp's Settings scene).
        #if os(iOS)
            ToolbarItem {
                Button {
                    showsSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        #endif
    }
}

private struct NoteRowView: View {
    let note: Note

    var body: some View {
        if note.isLocked {
            // No preview line: the row holds no plaintext to show.
            Label("Locked Note", systemImage: "lock.fill")
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(preview)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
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
private struct LockedNoteDetailView: View {
    let note: Note
    let model: AppModel
    @State private var password = ""
    @State private var errorMessage: String?

    var body: some View {
        PasswordPrompt(
            prompt: "This note is locked. Enter your account password to read it.",
            password: $password,
            error: errorMessage,
            isWorking: model.isWorking,
            buttonTitle: "Unlock"
        ) {
            unlock()
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
private struct LockNoteSheet: View {
    let model: AppModel
    let noteID: String
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            PasswordPrompt(
                prompt: "Enter your account password to lock this note. You'll need the same password to open it again.",
                password: $password,
                error: errorMessage,
                isWorking: model.isWorking,
                buttonTitle: "Lock Note"
            ) {
                lock()
            }
            .padding(24)
            .frame(maxWidth: 400, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Lock Note")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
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
