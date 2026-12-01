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

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.selectedNoteID) {
                if model.visibleNotes.isEmpty {
                    if model.searchQuery.isEmpty {
                        ContentUnavailableView("No Notes", systemImage: "doc")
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
                        // swipe opens the unlock flow instead of deleting —
                        // the selection shows the unlock prompt, which is
                        // the swipe's whole answer. A swipe is one row (no
                        // edit button: nothing here selects several).
                        guard let offset = offsets.first,
                            let note = model.visibleNotes.indices.contains(offset) ? model.visibleNotes[offset] : nil
                        else { return }
                        if note.isLocked {
                            model.selectedNoteID = note.id
                        } else {
                            model.deleteNote(at: IndexSet(integer: offset))
                            offerUndo()
                        }
                    }
                }
            }
            .searchable(text: $model.searchQuery)
            .navigationTitle("Notes")
            .safeAreaInset(edge: .bottom) {
                Group {
                    // One line, newest need first: a sync failure outranks
                    // the undo offer (it can expire unseen). The voice
                    // follows the kind: red where the user must act or the
                    // sync stopped; a self-healing failure (the server had
                    // a problem, the next trigger retries) and the undo
                    // offer stay secondary.
                    if let attention = model.attentionText {
                        attentionLine(
                            Text(attention).foregroundStyle(
                                model.attentionNeedsAction ? Color.red : Color.secondary
                            )
                        )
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
                .animation(.default, value: model.attentionText)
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
                        NoteEditorView(
                            note: note, text: model.editorText(for: note),
                            showsPreview: model.showsPreview,
                            wantsAutofocus: model.pendingAutofocusID == note.id
                        ) { text in
                            // An open locked note's text reseals into its
                            // blob; a plain note's is stored as text.
                            if model.isOpen(note.id) {
                                model.saveOpenLockedNote(id: note.id, to: text)
                            } else {
                                model.saveText(id: note.id, to: text)
                            }
                        }
                    }
                }
                .id(note.id)
                .safeAreaInset(edge: .bottom) {
                    // A Lock press's failure says so where the press was —
                    // the detail pane. (The lock sheet and the locked
                    // detail's own flows report inside their forms; the
                    // attention line belongs to sync.)
                    if let failure = model.lockFailure, failure.id == note.id {
                        ActionStatus(error: failure.message, isWorking: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                    }
                }
                .toolbar {
                    #if os(iOS)
                        // Compact widths hide the sidebar's toolbar with the
                        // sidebar, so New Note and Change Password stay
                        // reachable here too.
                        if horizontalSizeClass == .compact {
                            ToolbarItem(placement: .primaryAction) { newNoteButton }
                            ToolbarItem(placement: .primaryAction) { settingsButton }
                        }
                    #endif
                    if !note.isLocked || model.isOpen(note.id) {
                        ToolbarItem {
                            Button {
                                model.showsPreview.toggle()
                            } label: {
                                Label(
                                    model.showsPreview ? "Edit" : "Preview",
                                    systemImage: model.showsPreview ? "pencil" : "eye"
                                )
                            }
                        }
                        ToolbarItem {
                            Button {
                                model.lockPressed(for: note)
                            } label: {
                                // The outline lock is the action; the list
                                // row's lock.fill is the state. The name is
                                // the menu's: "Lock Note" (the sheet's own
                                // button is "Lock").
                                Label("Lock Note", systemImage: "lock")
                            }
                            #if os(iOS)
                                .keyboardShortcut("l", modifiers: .command)
                            #endif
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
        // List.
        #if os(macOS)
            .toolbar { appToolbar }
        #endif
        #if os(iOS)
            .sheet(isPresented: $showsSettings) {
                SettingsSheet(model: model)
            }
        #endif
        .sheet(item: $model.noteToLock) { note in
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
            model.startNewNote()
        } label: {
            Label("New Note", systemImage: "square.and.pencil")
        }
        // The macOS shortcut lives in the File > New Note command; on iOS
        // the button is the only holder.
        #if os(iOS)
            .keyboardShortcut("n", modifiers: .command)
        #endif
    }

    // The gear is iOS-only: macOS opens Settings from the app menu
    // ("Settings… ⌘,", NotesApp's Settings scene).
    #if os(iOS)
        @ToolbarContentBuilder
        private var settingsToolbarItem: some ToolbarContent {
            ToolbarItem(placement: .primaryAction) {
                settingsButton
            }
        }

        // The label names the sheet's one task — the form it opens — not a
        // destination.
        private var settingsButton: some View {
            Button {
                showsSettings = true
            } label: {
                Label("Change Password", systemImage: "gearshape")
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
            // The row stays selectable, so it keeps the primary voice — the
            // dimmed look is Apple's for unavailable things, so it lands on
            // the glyph alone and the text stays primary. The title is
            // inside the blob, so the generic label carries the row and the
            // relative date tells two locked rows apart.
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text("Locked Note")
                } icon: {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Text(updatedAt, format: .relative(presentation: .named))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(note.title)
                    .lineLimit(1)
                previewLine
            }
        }
    }

    /// The note's lines; a locked note has none.
    ///
    /// - Complexity: O(n) in the note text's length.
    private var lines: [Substring] {
        guard let text = note.text else { return [] }
        return text.split(whereSeparator: \.isNewline)
    }

    /// The text's second line, trimmed; nil when there is none or it is
    /// blank.
    ///
    /// - Complexity: O(n) in the note text's length.
    private var secondLine: String? {
        let body = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespaces) : ""
        if body.isEmpty {
            return nil
        }
        return body
    }

    // A relative Text keeps counting while the row is on screen; a
    // pre-formatted String went stale the moment it rendered. The named
    // presentation is the one sync's decrypt-failed message uses, so one
    // arrival time reads the same in the row and in the message.
    @ViewBuilder
    private var previewLine: some View {
        if let second = secondLine {
            Text(second)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            Text(updatedAt, format: .relative(presentation: .named))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var updatedAt: Date {
        Date(timeIntervalSince1970: Double(note.updatedAt) / 1000)
    }
}

private struct LockedNoteDetailView: View {
    let note: Note
    let model: AppModel
    @State private var password = ""
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if model.hasSessionPassword {
                if model.wasJustSealed(note.id) {
                    // This session sealed the note a press ago: the seal's
                    // result should show, and ending the press back in the
                    // editor would read as nothing happening. Unlock re-runs
                    // the session's own unlock — the cached password, the
                    // KDF being the progress.
                    VStack(alignment: .center, spacing: 16) {
                        Label("Locked Note", systemImage: "lock.fill")
                        Button("Unlock") { open() }
                        ActionStatus(error: errorMessage, isWorking: model.isWorking)
                    }
                    // Centered in the 400-pt column, not hung on its leading
                    // edge: this pane is the seal's result screen, and a
                    // left-hung label and button inside a centered column
                    // read as a layout accident.
                    .frame(maxWidth: .infinity, alignment: .center)
                } else {
                    // The session already verified the password (the app
                    // unlock, a previous note unlock or seal): open straight
                    // away, no prompt. The ~1 s KDF is the progress below.
                    ProgressView()
                        .task {
                            switch await model.unlockNote(id: note.id) {
                            case .done:
                                break  // the detail flips to the editor on its own
                            case .failed(let error):
                                errorMessage = error
                            case .noNote:
                                break  // nothing to open; the list drops the row on its next reload
                            case .noSessionPassword:
                                break  // the cache dropped: the render above flips to the prompt
                            }
                        }
                }
            } else {
                PasswordPrompt(
                    prompt: "This note is locked. Enter your password to read it.",
                    password: $password,
                    error: errorMessage,
                    isWorking: model.isWorking,
                    buttonTitle: "Unlock"
                ) {
                    unlock()
                }
            }
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Opens the sealed note with the session's cached password.
    private func open() {
        Task {
            switch await model.unlockNote(id: note.id) {
            case .done:
                break  // the detail flips to the editor on its own
            case .failed(let error):
                errorMessage = error
            case .noNote:
                break  // nothing to open; the list drops the row on its next reload
            case .noSessionPassword:
                break  // unreachable: the placeholder is the cached-password branch
            }
        }
    }

    private func unlock() {
        Task {
            // A second wrong password sets the same error: cleared first,
            // the change is seen and the prompt empties the field again.
            errorMessage = nil
            switch await model.unlockNote(id: note.id, password: password) {
            case .done:
                // The detail flips to the editor on its own; nothing to dismiss.
                break
            case .failed(let error):
                errorMessage = error
            case .noNote:
                // Nothing to open; the detail stands until the list's next reload drops the row.
                break
            case .noSessionPassword:
                break  // unreachable: the prompt collected the password
            }
        }
    }
}

/// Seals one note under the typed password.
///
/// The sheet only opens when the
/// session holds no verified password — lockPressed locks straight away
/// when it does — and the password is verified against the keyring before
/// anything seals, so a typo can never produce a note nobody can open.
private struct LockNoteSheet: View {
    let model: AppModel
    let note: Note
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            PasswordPrompt(
                prompt: "Enter your password to lock this note. You'll need the same password to unlock it again.",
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
        Task {
            // A second wrong password sets the same error: cleared first,
            // the change is seen and the prompt empties the field again.
            errorMessage = nil
            switch await model.lockNote(id: note.id, password: password) {
            case .done, .noNote:
                // A gone note has nothing to seal; the sheet leaves either way.
                dismiss()
            case .failed(let error):
                errorMessage = error
            case .noSessionPassword:
                break  // unreachable: the sheet collected the password
            }
        }
    }
}
