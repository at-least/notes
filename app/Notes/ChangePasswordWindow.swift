#if os(macOS)
  import SwiftUI

  let changePasswordWindowID = "change-password"

  struct ChangePasswordMenuItem: View {
    let model: AppModel?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
      Button("Change Password…") { openWindow(id: changePasswordWindowID) }
        .keyboardShortcut(",")
        // With no model the window it opens is empty
        .disabled(model == nil)
    }
  }

  struct ChangePasswordWindow: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    private var pane: Decisions.ChangePasswordPane {
      Decisions.changePasswordPane(model.route)
    }

    var body: some View {
      Group {
        switch pane {
        case .form:
          ChangePasswordForm(model: model)
            .onAppear { model.openChangeForm() }
            .onDisappear { model.closeChangeForm() }
        case .unavailable(let why):
          ContentUnavailableView {
            Label("Change Password", systemImage: "key")
          } description: {
            Text(why.text)
          }
          .frame(width: 400, height: 220)
        }
      }
      // The form goes with the notes screen, and with the change that finished: the model ends it.
      .onChange(of: Decisions.changePasswordWindowStands(pane, form: model.changeForm)) {
        wasForm, isForm in
        if wasForm, !isForm {
          dismiss()
        }
      }
    }
  }
#endif
