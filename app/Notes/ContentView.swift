import NotesCrypto
import NotesSync
import SwiftUI

struct ContentView: View {
  let model: AppModel
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass

  var body: some View {
    @Bindable var model = model
    NavigationSplitView {
      List(selection: Binding(get: { model.selectedNoteID }, set: { model.select($0) })) {
        ForEach(model.visibleNotes) { note in
          NoteRowView(model: model, note: note)
            // Not onDelete: the list takes the row out as it is pressed, and the row of a note that stays does not come
            // back (iOS 27.2 simulator, measured 2026-12-24).
            .swipeActions {
              Button("Delete", systemImage: "trash") { model.pressDelete(note) }.tint(.red)
            }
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
          if let line = model.attentionLine {
            AttentionRow(model: model, line: line)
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
      if let note = model.selectedNote, let detail = model.detail {
        Group {
          switch detail {
          case .plain(let text), .copy(let text):
            let edited = model.editedNote
            NoteEditorView(
              note: note,
              showsPreview: model.showsPreview,
              focusRequest: model.focusRequest,
              text: text,
              onEdit: { shown, text in
                model.editTyped(id: note.id, in: edited, from: shown, to: text)
              },
              onMake: { model.editor = $0 }
            )
            .disabled(model.lockPress?.isWorking == true)
          case .lockedLook(let line):
            LockedNoteDetailView(note: note, model: model, layout: .lockedLook, line: line)
          case .opening(let line):
            LockedNoteDetailView(note: note, model: model, layout: .opening, line: line)
          case .prompt(let line):
            LockedNoteDetailView(note: note, model: model, layout: .prompt, line: line)
          }
        }
        .id(note.id)
        .safeAreaInset(edge: .bottom) {
          Group {
            if let press = model.lockPress, press.noteID == note.id {
              ActionStatus(error: press.failure, isWorking: press.isWorking)
            } else if let failure = model.noteStoreFailure {
              ActionStatus(error: failure)
            } else if horizontalSizeClass == .compact, let line = model.attentionLineUnderNote {
              AttentionRow(model: model, line: line)
                .padding(.top, 6)
                .accessibilityIdentifier("DetailAttentionLine")
            }
          }
          .animation(.default, value: model.attentionLineUnderNote)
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
          if detail.text != nil {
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
                Label(
                  "Lock Note", systemImage: Decisions.lockToolbarGlyph(noteIsLocked: note.isLocked))
              }
              #if os(iOS)
                .keyboardShortcut("l", modifiers: .command)
              #endif
              .accessibilityIdentifier("LockToolbar")
              .disabled(!model.isLockNoteEnabled)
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
      .sheet(
        isPresented: Binding(
          get: { model.changeForm?.isShown == true },
          set: { $0 ? model.openChangeForm() : model.closeChangeForm() })
      ) {
        ChangePasswordSheet(model: model)
        .interactiveDismissDisabled(model.changeForm?.isWorking == true)
      }
    #endif
    .sheet(
      item: Binding(get: { model.lockSheet }, set: { if $0 == nil { model.lockSheetDismissed() } })
    ) { sheet in
      LockNoteSheet(model: model, noteID: sheet.noteID)
        .interactiveDismissDisabled(model.lockSheet?.isWorking == true)
    }
    .alert(
      Text(Message.useThisServerTitle.text),
      isPresented: Binding(
        get: { serverAskedAbout != nil },
        // Continue has the form in its place by the time the alert says that it is gone, or is still to be heard
        set: { if !$0, serverAskedAbout != nil { model.cancelServerSwitch() } }),
      presenting: serverAskedAbout
    ) { server in
      Button("Cancel", role: .cancel) {}
      Button("Continue") { model.continueToUseThisServer(server) }
    } message: { server in
      Text(server.whatUsingItDoes.text)
    }
    .sheet(
      isPresented: Binding(
        get: { model.serverSwitch?.form != nil },
        set: { if !$0 { model.cancelServerSwitch() } })
    ) {
      UseThisServerSheet(model: model)
        .interactiveDismissDisabled(model.serverSwitch?.form?.isWorking == true)
    }
  }

  private var serverAskedAbout: OtherServer? {
    guard case .asking(let server) = model.serverSwitch else { return nil }
    return server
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
      model.act { await model.openNewNote() }
    } label: {
      Label("New Note", systemImage: "square.and.pencil")
    }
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

    private var changePasswordButton: some View {
      Button {
        model.openChangeForm()
      } label: {
        Label("Change Password", systemImage: "key")
      }
    }
  #endif
}

private struct AttentionRow: View {
  let model: AppModel
  let line: AttentionLine

  var body: some View {
    HStack {
      Text(words).foregroundStyle(line.isError ? Color.red : Color.secondary)
      if line.offersToUseThisServer || model.undoOffer != nil {
        Spacer()
      }
      if line.offersToUseThisServer {
        Button {
          model.askToUseThisServer()
        } label: {
          #if os(iOS)
            Text(Message.useThisServer.text)
              .multilineTextAlignment(.trailing)
              .frame(minHeight: 44)
              .contentShape(Rectangle())
          #else
            Text(Message.useThisServer.text)
          #endif
        }
      }
      if model.undoOffer != nil {
        Button {
          model.undoDelete()
        } label: {
          // The frame is the target.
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
    case .changedBeforeDelete:
      return Message.changedBeforeDelete.text
    case .changeFailed(let why):
      return Message.changeDidNotFinish(because: why).text
    case .sync(let message, _):
      return message
    case .serverWithoutTheNotes:
      return Message.serverWithoutTheNotes.text
    case .serverWithoutTheNotesAndChangeFailed(let why):
      return Message.serverWithoutTheNotes.text + " "
        + Message.changeDidNotFinish(because: why).text
    case .storeFailure(let failure):
      return failure.text
    case .changeNotFinished:
      return Message.changeNotFinished.text
    case .leftNotes(updatedAt: let times):
      return model.leftNotesMessage(updatedAt: times).text
    case .passwordChanged:
      return Message.passwordChanged.text
    case .undoOffer:
      return "Note deleted."
    }
  }
}

private struct NoteRowView: View {
  let model: AppModel
  let note: Note

  // The glyph sits on the second line, so a locked row's lines start at the plain rows' edge; only the glyph is
  // dimmed: a dimmed row says unavailable, and the row stays selectable.
  var body: some View {
    let lines = model.rowLines(of: note)
    VStack(alignment: .leading, spacing: 4) {
      Text(lines.title)
        .lineLimit(1)
      HStack(spacing: 6) {
        if lines.isLocked {
          Image(systemName: "lock.fill")
            .imageScale(.small)
            .accessibilityHidden(true)
        }
        Text(lines.date)
          .fixedSize()
        if let preview = lines.preview {
          Text(preview)
        }
      }
      .font(.footnote)
      .foregroundStyle(.secondary)
      .lineLimit(1)
    }
  }
}

private struct LockedNoteDetailView: View {
  enum Layout {
    case lockedLook
    case opening
    case prompt
  }

  let note: Note
  let model: AppModel
  let layout: Layout
  let line: LockedLine
  @State private var password = ""

  var body: some View {
    switch layout {
    case .lockedLook:
      VStack(alignment: .center, spacing: 16) {
        Label(model.rowLines(of: note).title, systemImage: "lock.fill")
        unlockButton
        ActionStatus(error: line.failure, isWorking: line.isWorking)
      }
      // Centered, not hung from the top like the forms: a top-hung label and button read as a layout accident.
      .padding(24)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    case .opening:
      VStack(spacing: 16) {
        ActionStatus(error: line.failure, isWorking: line.isWorking)
        // This state has no field, so without the button a failure would have no way back but another note.
        if line.failure != nil {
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
          error: line.failure,
          isWorking: line.isWorking,
          buttonTitle: "Unlock"
        ) {
          Task { await model.openLockedNote(id: note.id, password: Password(password)) }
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
    .disabled(line.isWorking)
  }
}

extension OtherServer {
  var whatUsingItDoes: Message {
    switch self {
    case .noKeyring: .useServerWithNoPassword
    case .anotherKeyring: .useServerWithAnotherPassword
    }
  }
}

struct UseThisServerSheet: View {
  let model: AppModel

  var body: some View {
    NavigationStack {
      FormColumn {
        // Each form holds what is typed into it, so the one that takes its place comes with an empty field
        switch model.serverSwitch {
        case .newPassword(let form):
          CreatePasswordForm(form: form) { password in
            Task { await model.useThisServer(password: password) }
          }
        case .serversPassword(let form):
          ServersPasswordForm(form: form) { password in
            Task { await model.useThisServer(password: password) }
          }
        case .asking, nil:
          EmptyView()
        }
      }
      .navigationTitle("Use This Server")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { model.cancelServerSwitch() }
            .disabled(model.serverSwitch?.form?.isWorking == true)
        }
      }
    }
  }
}

private struct ServersPasswordForm: View {
  let form: FormState
  let use: (Password) -> Void
  @State private var password = ""

  var body: some View {
    PasswordPrompt(
      prompt: Message.serversPasswordPrompt.text, password: $password, error: form.failure,
      isWorking: form.isWorking, buttonTitle: "Use This Server"
    ) {
      use(Password(password))
    }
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
          prompt:
            "Enter your password to lock this note. You'll need the same password to unlock it again.",
          password: $password,
          error: sheet?.failure,
          isWorking: sheet?.isWorking ?? false,
          buttonTitle: "Lock"
        ) {
          Task { await model.submitLockSheet(noteID: noteID, password: Password(password)) }
        }
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          // A Cancel while the seal runs would leave a note still locking behind a sheet already gone.
          Button("Cancel") { dismiss() }
            .disabled(sheet?.isWorking ?? false)
        }
      }
    }
    // .medium, not a .height detent: a fixed height clips the form at accessibility text sizes.
    .presentationDetents([.medium])
  }
}
