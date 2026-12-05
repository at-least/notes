import NotesSync
import SwiftUI

struct ContentView: View {
    let model: AppModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #if os(iOS)
        @State private var showsSettings = false
    #endif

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
                        // so one missed undo would lose it for good: unless
                        // the session holds a copy open, its swipe opens
                        // the unlock flow instead of deleting — the
                        // selection shows the unlock prompt, which is the
                        // swipe's whole answer. An open copy's swipe deletes
                        // like any other's; the undo offer restores the
                        // row, blob and all. A swipe is one row (no edit
                        // button: nothing here selects several).
                        guard let offset = offsets.first,
                            let note = model.visibleNotes.indices.contains(offset) ? model.visibleNotes[offset] : nil
                        else { return }
                        if note.isLocked, !model.isOpen(note.id) {
                            model.selectedNoteID = note.id
                        } else {
                            model.delete(note)
                        }
                    }
                }
            }
            .searchable(text: $model.searchQuery)
            .navigationTitle("Notes")
            .safeAreaInset(edge: .bottom) {
                Group {
                    // One row, whatever it says. The words are the first
                    // that stands — a sync failure, then a refusal of a
                    // create, delete or undo (they happen at the list, with
                    // no detail pane to say so), then the undo offer's own
                    // sentence — but only the words: the Undo button stands
                    // at the trailing edge while an offer lives, so a sync
                    // message that stays up never takes the five seconds of
                    // a delete back with it.
                    if let text = attentionMessage {
                        attentionLine(
                            HStack {
                                Text(text).foregroundStyle(attentionColor)
                                if model.undoOffer != nil {
                                    Spacer()
                                    Button("Undo") { model.undoDelete() }
                                }
                            }
                        )
                    }
                }
                .animation(.default, value: model.attentionText)
                .animation(.default, value: model.storeFailure)
                .animation(.default, value: model.undoOffer)
            }
            #if os(iOS)
                .toolbar { appToolbar }
                // Change Password's button tried the bottom bar and it
                // broke searchable: with a bottom-bar item present the
                // search field left the accessibility tree entirely
                // (measured on the iOS 27.2 simulator, 2026-11-28), so it
                // stays in the top bar.
                .toolbar { settingsToolbarItem }
            #endif
        } detail: {
            if let note = model.selectedNote {
                Group {
                    if note.isLocked, !model.isOpen(note.id) {
                        LockedNoteDetailView(note: note, model: model)
                    } else {
                        NoteEditorView(
                            note: note,
                            showsPreview: model.showsPreview,
                            wantsAutofocus: model.pendingAutofocusID == note.id,
                            text: Binding(
                                get: { model.editorText(for: note) },
                                set: { text in
                                    // The model routes by its own copy, not
                                    // by this render's: a copy a sync closed
                                    // between the two must not take a
                                    // keystroke as plaintext.
                                    model.saveEdit(id: note.id, to: text)
                                })
                        )
                        // Nothing can be typed into the window between a
                        // press's read of the text and its write: the
                        // indicator below stands in the editor's place.
                        .disabled(model.lockPress?.working == true)
                    }
                }
                .id(note.id)
                .safeAreaInset(edge: .bottom) {
                    // A failure says so where it happened — the detail
                    // pane: a Lock press's under the note it named, a
                    // refused store write's under the open note, its typed
                    // text still on screen. (The lock sheet and the locked
                    // detail's own flows report inside their forms; the
                    // attention line is sync's, and the store's for a refused
                    // create, delete or undo.)
                    Group {
                        if let press = model.lockPress, press.noteID == note.id {
                            ActionStatus(error: press.failure, isWorking: press.working)
                        } else if let failure = model.noteStoreFailure {
                            ActionStatus(error: failure, isWorking: false)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
                .toolbar {
                    #if os(iOS)
                        // Compact widths hide the sidebar's toolbar with
                        // the sidebar, so New Note stays reachable here.
                        // Change Password does not: one entry point, the
                        // list's, and the note's own toolbar keeps to the
                        // note.
                        if horizontalSizeClass == .compact {
                            ToolbarItem(placement: .primaryAction) { newNoteButton }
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
                                model.pressLock()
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
                            // One press at a time: a second press during a
                            // seal would report a failure for a seal that
                            // succeeded.
                            .disabled(!model.lockNoteEnabled)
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
        .sheet(item: $model.lockSheet) { sheet in
            LockNoteSheet(model: model, noteID: sheet.noteID)
                // The swipe down is a Cancel too, while the seal runs.
                .interactiveDismissDisabled(model.lockSheet?.working == true)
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
            model.newNote()
        } label: {
            Label("New Note", systemImage: "square.and.pencil")
        }
        // The macOS shortcut lives in the File > New Note command; on iOS
        // the button is the only holder.
        #if os(iOS)
            .keyboardShortcut("n", modifiers: .command)
        #endif
    }

    // The Change Password button is iOS-only: macOS opens the form from
    // the app menu ("Settings… ⌘,", NotesApp's Settings scene).
    #if os(iOS)
        @ToolbarContentBuilder
        private var settingsToolbarItem: some ToolbarContent {
            ToolbarItem(placement: .primaryAction) {
                settingsButton
            }
        }

        // The label names the sheet's one task — the form it opens — not a
        // destination, and the key is that task's: a gear promises a list
        // of settings, and this opens one form.
        private var settingsButton: some View {
            Button {
                showsSettings = true
            } label: {
                Label("Change Password", systemImage: "key")
            }
        }
    #endif

    /// The attention line's words.
    ///
    /// The sync's message, else the refusal the list owns (a create, delete,
    /// undo or read), else the undo offer's sentence. Nil shows no row.
    private var attentionMessage: String? {
        if let message = model.attentionText { return message }
        if let failure = model.listStoreFailure { return failure.text }
        return model.undoOffer == nil ? nil : "Note deleted."
    }

    /// Red where the user must act or the sync stopped, and for a refusal
    /// the list owns; secondary for a self-healing failure (the server had
    /// a problem, the next trigger retries) and for the undo offer.
    private var attentionColor: Color {
        if model.attentionText != nil {
            return model.attentionNeedsAction ? .red : .secondary
        }
        return model.listStoreFailure == nil ? .secondary : .red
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

    // A row reads as the preview does, markers gone: it shows what the note
    // says, not how that is written down. `Note.title` keeps the source's
    // first line, which sync's messages and the conflict copy quote.
    var body: some View {
        if note.isLocked {
            // The row stays selectable, so it keeps the primary voice — a
            // dimmed look says unavailable, so it lands on the glyph alone
            // and the text stays primary. The title is inside the blob, so
            // the generic label carries the row and the relative date tells
            // two locked rows apart.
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
                Text(Markdown.plain(line: note.title).isEmpty ? note.title : Markdown.plain(line: note.title))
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
        let body = lines.count > 1 ? Markdown.plain(line: lines[1].trimmingCharacters(in: .whitespaces)) : ""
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

    private var detail: LockedDetail? {
        model.lockedDetail.flatMap { $0.noteID == note.id ? $0 : nil }
    }

    var body: some View {
        Group {
            switch layout {
            case .justSealed:
                // This session sealed the note a press ago: the seal's
                // result should show, and ending the press back in the
                // editor would read as nothing happening. Unlock re-runs the
                // session's own open — the cached password, the KDF being
                // the progress.
                VStack(alignment: .center, spacing: 16) {
                    Label("Locked Note", systemImage: "lock.fill")
                    Button("Unlock") {
                        Task { await model.openLockedNote(id: note.id) }
                    }
                    .disabled(detail?.working ?? false)
                    ActionStatus(error: detail?.failure, isWorking: detail?.working ?? false)
                }
                // Centered in the 400-pt column, not hung on its leading
                // edge: this pane is the seal's result screen, and a
                // left-hung label and button inside a centered column
                // read as a layout accident.
                .frame(maxWidth: .infinity, alignment: .center)
            case .opening:
                // The session already verified the password (the app
                // unlock, a previous note unlock or seal): the model opens
                // the note on its own, no prompt. The ~1 s KDF is the
                // progress below; a failure takes its place, and a refused
                // password has already dropped the cache, so the render
                // turns to the prompt with the sentence.
                ActionStatus(error: detail?.failure, isWorking: detail?.working ?? false)
            case .prompt:
                PasswordPrompt(
                    prompt: "This note is locked. Enter your password to read it.",
                    password: $password,
                    error: detail?.failure,
                    isWorking: detail?.working ?? false,
                    buttonTitle: "Unlock"
                ) {
                    Task { await model.openLockedNote(id: note.id, password: password) }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var layout: LockedDecisions.LockedDetailLayout {
        LockedDecisions.lockedDetailLayout(
            justSealed: detail?.justSealed ?? false, hasVerifiedPassword: model.hasVerifiedPassword)
    }
}

/// Seals one note under the typed password.
///
/// The sheet opens when the session holds no verified password, or when
/// the keyring refused the session's — pressLock seals straight away
/// otherwise — and the password is verified against the keyring before
/// anything seals, so a typo can never produce a note nobody can open.
private struct LockNoteSheet: View {
    let model: AppModel
    let noteID: String
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""

    private var sheet: LockSheet? {
        model.lockSheet.flatMap { $0.noteID == noteID ? $0 : nil }
    }

    var body: some View {
        NavigationStack {
            PasswordPrompt(
                prompt: "Enter your password to lock this note. You'll need the same password to unlock it again.",
                password: $password,
                error: sheet?.failure,
                isWorking: sheet?.working ?? false,
                buttonTitle: "Lock"
            ) {
                Task { await model.submitLockSheet(password: password) }
            }
            .padding(24)
            .frame(maxWidth: 400, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Disabled while the seal runs: the sheet closes by
                    // itself when the seal ends, and a Cancel in that window
                    // would leave a note still locking behind a sheet already
                    // gone.
                    Button("Cancel") { dismiss() }
                        .disabled(sheet?.working ?? false)
                }
            }
        }
        // .medium, not a .height detent: SwiftUI has no content-fitting
        // detent, and a fixed height clips the form at accessibility text
        // sizes (skipped on that cost).
        .presentationDetents([.medium])
    }
}
