import NotesSync
import SwiftUI

struct ContentView: View {
    let model: AppModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #if os(iOS)
        @State private var showsChangePassword = false
    #endif

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.selectedNoteID) {
                ForEach(model.visibleNotes) { note in
                    NoteRowView(note: note)
                }
                .onDelete { offsets in
                    guard let offset = offsets.first,
                        let note = model.visibleNotes.indices.contains(offset) ? model.visibleNotes[offset] : nil
                    else { return }
                    model.delete(note)
                }
            }
            .searchable(text: $model.searchQuery)
            .navigationTitle("Notes")
            .overlay {
                // Over the list, not a row of it: as a row it is a card brighter than a failure standing under it.
                if model.visibleNotes.isEmpty {
                    emptyList.allowsHitTesting(false)
                }
            }
            .safeAreaInset(edge: .bottom) {
                Group {
                    // Undo follows the offer, not the line: a sync message that stands must not hide a delete's
                    // five seconds of Undo.
                    if let line = model.attentionLine {
                        AttentionRow(line: line, undoOffered: model.undoOffer != nil) { model.undoDelete() }
                            .padding(.horizontal, 28)
                            .padding(.vertical, 6)
                    }
                }
                .animation(.default, value: model.attentionLine)
                .animation(.default, value: model.undoOffer)
            }
            #if os(iOS)
                .toolbar { appToolbar }
                // Not in the bottom bar: with a bottom-bar item present the search field leaves the accessibility
                // tree (iOS 27.2 simulator, measured 2026-11-28).
                .toolbar { changePasswordToolbarItem }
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
                            focusesOnAppear: model.pendingAutofocusID == note.id,
                            text: Binding(
                                get: { model.editorText(for: note) },
                                set: { text in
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
                        } else if horizontalSizeClass == .compact, let line = model.attentionLine {
                            // A compact width covers the list and its line with the note; a regular width has the list's.
                            AttentionRow(line: line, undoOffered: model.undoOffer != nil) { model.undoDelete() }
                                .padding(.top, 6)
                                .accessibilityIdentifier("DetailAttentionLine")
                        }
                    }
                    .animation(.default, value: model.attentionLine)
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
            .sheet(isPresented: $showsChangePassword) {
                ChangePasswordSheet(model: model)
            }
        #endif
        .sheet(item: Binding(get: { model.lockSheet }, set: { if $0 == nil { model.lockSheetDismissed() } })) { sheet in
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

    @ViewBuilder
    private var emptyList: some View {
        if model.searchQuery.isEmpty {
            ContentUnavailableView("No Notes", systemImage: "doc")
        } else {
            ContentUnavailableView.search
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
        private var changePasswordToolbarItem: some ToolbarContent {
            ToolbarItem(placement: .primaryAction) {
                changePasswordButton
            }
        }

        // A key, not a gear: a gear promises a list of settings, and this opens one form.
        private var changePasswordButton: some View {
            Button {
                showsChangePassword = true
            } label: {
                Label("Change Password", systemImage: "key")
            }
        }
    #endif
}

private struct AttentionRow: View {
    let line: AttentionLine
    let undoOffered: Bool
    let undo: () -> Void

    var body: some View {
        HStack {
            Text(words).foregroundStyle(line.isError ? Color.red : Color.secondary)
            if undoOffered {
                Spacer()
                Button(action: undo) {
                    // The frame is the target: a footnote's word alone is a tap of about 30 by 15 pt (measured
                    // 2026-12-06), and the offer stands for five seconds.
                    #if os(iOS)
                        Text("Undo")
                            .frame(width: 44, height: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    #else
                        Text("Undo")
                    #endif
                }
            }
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var words: String {
        switch line {
        case .sync(let message, _):
            return message
        case .storeFailure(let failure):
            return failure.text
        case .leftNotes(updatedAt: let times):
            return Message.changedLeftNotes(updatedAt: times).text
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
        switch layout {
        case .justSealed:
            VStack(alignment: .center, spacing: 16) {
                Label("Locked Note", systemImage: "lock.fill")
                unlockButton
                ActionStatus(error: detail?.failure, isWorking: detail?.working ?? false)
            }
            // Centered, not hung from the top like the forms: a top-hung label and button read as a layout accident.
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        case .opening:
            VStack(spacing: 16) {
                ActionStatus(error: detail?.failure, isWorking: detail?.working ?? false)
                // This state has no field, so without the button a failure would have no way back but another note.
                if detail?.failure != nil {
                    unlockButton
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        case .prompt:
            FormColumn {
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
    }

    private var unlockButton: some View {
        Button("Unlock") {
            Task { await model.openLockedNote(id: note.id) }
        }
        #if os(iOS)
            .buttonStyle(.borderedProminent)
        #endif
        .disabled(detail?.working ?? false)
    }

    private var layout: Decisions.LockedDetailLayout {
        Decisions.lockedDetailLayout(
            justSealed: detail?.justSealed ?? false, hasVerifiedPassword: model.hasVerifiedPassword,
            asksForPassword: detail?.asksForPassword ?? false)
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
            FormColumn {
                PasswordPrompt(
                    prompt: "Enter your password to lock this note. You'll need the same password to unlock it again.",
                    password: $password,
                    error: sheet?.failure,
                    isWorking: sheet?.working ?? false,
                    buttonTitle: "Lock"
                ) {
                    Task { await model.submitLockSheet(password: password) }
                }
            }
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
