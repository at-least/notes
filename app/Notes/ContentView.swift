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
                        guard let offset = offsets.first,
                            let note = model.visibleNotes.indices.contains(offset) ? model.visibleNotes[offset] : nil
                        else { return }
                        switch LockedDecisions.swipeAction(isLocked: note.isLocked, isOpen: model.isOpen(note.id)) {
                        case .selectForUnlock:
                            model.selectedNoteID = note.id
                        case .delete:
                            model.delete(note)
                        }
                    }
                }
            }
            .searchable(text: $model.searchQuery)
            .navigationTitle("Notes")
            .safeAreaInset(edge: .bottom) {
                Group {
                    // Undo follows the offer, not the line: a sync message that stands must not hide a delete's
                    // five seconds of Undo.
                    if let line = model.attentionLine {
                        HStack {
                            Text(words(of: line)).foregroundStyle(line.isError ? Color.red : Color.secondary)
                            if model.undoOffer != nil {
                                Spacer()
                                Button("Undo") { model.undoDelete() }
                            }
                        }
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.vertical, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.default, value: model.attentionLine)
                .animation(.default, value: model.storeFailure)
                .animation(.default, value: model.undoOffer)
            }
            #if os(iOS)
                .toolbar { appToolbar }
                // Not in the bottom bar: with a bottom-bar item present the search field leaves the accessibility
                // tree (iOS 27.2 simulator, measured 2026-11-28).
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
                        .disabled(model.lockPress?.working == true)
                    }
                }
                .id(note.id)
                .safeAreaInset(edge: .bottom) {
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
                        // Compact widths hide the sidebar's toolbar with the sidebar, so New Note stays reachable here.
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
                                Label("Lock Note", systemImage: "lock")
                            }
                            #if os(iOS)
                                .keyboardShortcut("l", modifiers: .command)
                            #endif
                            .accessibilityIdentifier("LockToolbar")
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
        // macOS 27.2 parks items attached to the sidebar's List in the ">>" overflow menu at every window width, so
        // they go on the split view; iPhone shows nothing for a toolbar on the split view before a note is
        // selected, so there they stay on the List.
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
        // On macOS the File > New Note command holds the shortcut.
        #if os(iOS)
            .keyboardShortcut("n", modifiers: .command)
        #endif
    }

    #if os(iOS)
        @ToolbarContentBuilder
        private var settingsToolbarItem: some ToolbarContent {
            ToolbarItem(placement: .primaryAction) {
                settingsButton
            }
        }

        // A key, not a gear: a gear promises a list of settings, and this opens one form.
        private var settingsButton: some View {
            Button {
                showsSettings = true
            } label: {
                Label("Change Password", systemImage: "key")
            }
        }
    #endif

    private func words(of line: AttentionLine) -> String {
        switch line {
        case .sync(let message, _):
            return message
        case .storeFailure(let failure):
            return failure.text
        case .undoOffer:
            return "Note deleted."
        }
    }
}

private struct NoteRowView: View {
    let note: Note

    var body: some View {
        if note.isLocked {
            // Only the glyph is dimmed: a dimmed row says unavailable, and the row stays selectable.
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

    private var lines: [Substring] {
        guard let text = note.text else { return [] }
        return text.split(whereSeparator: \.isNewline)
    }

    private var secondLine: String? {
        let body = lines.count > 1 ? Markdown.plain(line: lines[1].trimmingCharacters(in: .whitespaces)) : ""
        if body.isEmpty {
            return nil
        }
        return body
    }

    // The named presentation is the one sync's decrypt-failed message uses, so one arrival time reads the same in
    // the row and in the message.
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
                VStack(alignment: .center, spacing: 16) {
                    Label("Locked Note", systemImage: "lock.fill")
                    Button("Unlock") {
                        Task { await model.openLockedNote(id: note.id) }
                    }
                    .disabled(detail?.working ?? false)
                    ActionStatus(error: detail?.failure, isWorking: detail?.working ?? false)
                }
                // Centered, not hung on the column's leading edge like the forms: a left-hung label and button
                // read as a layout accident.
                .frame(maxWidth: .infinity, alignment: .center)
            case .opening:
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
                    // A Cancel while the seal runs would leave a note still locking behind a sheet already gone.
                    Button("Cancel") { dismiss() }
                        .disabled(sheet?.working ?? false)
                }
            }
        }
        // .medium, not a .height detent: a fixed height clips the form at accessibility text sizes.
        .presentationDetents([.medium])
    }
}
