import NotesSync
import SwiftUI

struct ContentView: View {
    let model: AppModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #if os(iOS)
        @State private var showsSettings = false
    #endif
    @State private var showsUndo = false
    @State private var undoTimer: Task<Void, Never>?
    @State private var noteToLock: Note?
    @State private var showsPreview = false

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.selectedNoteID) {
                if model.visibleNotes.isEmpty {
                    if model.searchQuery.isEmpty {
                        ContentUnavailableView("No Notes", systemImage: "square.and.pencil")
                    } else {
                        ContentUnavailableView.search
                    }
                } else {
                    ForEach(model.visibleNotes) { note in
                        NoteRowView(note: note)
                    }
                    .onDelete { offsets in
                        // A locked note's plaintext is nowhere on the device,
                        // so one missed undo would lose it for good: its
                        // swipe opens the unlock flow instead of deleting.
                        var deletable = IndexSet()
                        for offset in offsets where !model.visibleNotes[offset].isLocked {
                            deletable.insert(offset)
                        }
                        if let locked = offsets.first(where: { model.visibleNotes[$0].isLocked }) {
                            model.selectedNoteID = model.visibleNotes[locked].id
                        }
                        guard !deletable.isEmpty else { return }
                        model.deleteNote(at: deletable)
                        offerUndo()
                    }
                }
            }
            .searchable(text: $model.searchQuery)
            .refreshable { await model.syncNow() }
            .navigationTitle("Notes")
            .safeAreaInset(edge: .bottom) {
                if let attention = model.attentionText {
                    attentionLine(Text(attention))
                } else if showsUndo {
                    attentionLine(
                        HStack {
                            Text("Note deleted.")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Undo") {
                                undoTimer?.cancel()
                                withAnimation { showsUndo = false }
                                model.undoDelete()
                            }
                        }
                    )
                }
            }
            #if os(iOS)
                .toolbar { appToolbar }
                // The gear tried the bottom bar and it broke searchable: with a
                // bottom-bar item present the search field left the
                // accessibility tree entirely (measured on the iOS 27.2
                // simulator, 2026-11-28), so it stays in the top bar.
                .toolbar { settingsToolbarItem }
            #endif
        } detail: {
            if let note = model.selectedNote {
                Group {
                    if note.isLocked, !model.isOpen(note.id) {
                        LockedNoteDetailView(note: note, model: model)
                    } else {
                        NoteEditorView(note: note, text: model.editorText(for: note), showsPreview: showsPreview) { text in
                            model.saveText(id: note.id, to: text)
                        }
                    }
                }
                .id(note.id)
                .onChange(of: note.id) {
                    showsPreview = false
                }
                .toolbar {
                    #if os(iOS)
                        // Compact widths hide the sidebar's toolbar with the
                        // sidebar, so New Note stays reachable here too.
                        if horizontalSizeClass == .compact {
                            ToolbarItem(placement: .primaryAction) { newNoteButton }
                        }
                    #endif
                    if !note.isLocked || model.isOpen(note.id) {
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
                            Button {
                                if model.isOpen(note.id) {
                                    Task { await model.relockOpenNote(id: note.id) }
                                } else {
                                    noteToLock = note
                                }
                            } label: {
                                Label("Lock", systemImage: "lock.fill")
                            }
                            .keyboardShortcut("l", modifiers: .command)
                            .accessibilityIdentifier("LockToolbar")
                        }
                    }
                }
            } else if !model.visibleNotes.isEmpty {
                // An empty list already tells this story; a second empty state
                // would repeat it.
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
        // List; compact widths repeat New Note in the detail because the
        // sidebar's bar hides with the sidebar.
        #if os(macOS)
            .toolbar { appToolbar }
        #endif
        #if os(iOS)
            .sheet(isPresented: $showsSettings) {
                SettingsSheet(model: model)
            }
        #endif
        .sheet(item: $noteToLock) { note in
            LockNoteSheet(model: model, note: note)
        }
    }

    @ToolbarContentBuilder
    private var appToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            newNoteButton
        }
    }

    private var newNoteButton: some View {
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
        @ToolbarContentBuilder
        private var settingsToolbarItem: some ToolbarContent {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showsSettings = true
                } label: {
                    Label("Change Password", systemImage: "gearshape")
                }
            }
        }
    #endif

    private func offerUndo() {
        withAnimation { showsUndo = true }
        undoTimer?.cancel()
        undoTimer = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            withAnimation { showsUndo = false }
        }
    }

    private func attentionLine(_ content: some View) -> some View {
        content
            .font(.footnote)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.vertical, 6)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

private struct NoteRowView: View {
    let note: Note

    var body: some View {
        if note.isLocked {
            Label("Locked Note", systemImage: "lock.fill")
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .lineLimit(1)
                Text(preview)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var lines: [Substring] {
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

private struct LockedNoteDetailView: View {
    let note: Note
    let model: AppModel
    @State private var password = ""
    @State private var errorMessage: String?

    var body: some View {
        PasswordPrompt(
            prompt: "This note is locked. Enter your password to read it.",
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
            // On success the detail flips to the editor on its own; nothing to dismiss.
        }
    }
}

private struct LockNoteSheet: View {
    let model: AppModel
    let note: Note
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            PasswordPrompt(
                prompt: "Enter your password to lock this note. You'll need the same password to open it again.",
                password: $password,
                error: errorMessage,
                isWorking: model.isWorking,
                buttonTitle: "Lock"
            ) {
                lock()
            }
            .padding(24)
            .frame(maxWidth: 400, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        // .medium, not a .height detent: SwiftUI has no content-fitting
        // detent, and a fixed height clips the form at accessibility text
        // sizes (audit 2026-11-28, skipped on that cost).
        .presentationDetents([.medium])
    }

    private func lock() {
        guard !password.isEmpty, !model.isWorking else { return }
        Task {
            if let error = await model.lockNote(id: note.id, password: password) {
                errorMessage = error
            } else {
                dismiss()
            }
        }
    }
}
