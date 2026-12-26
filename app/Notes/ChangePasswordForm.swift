import NotesCrypto
import SwiftUI

/// A plain VStack, not Form: FormColumn says why.
struct ChangePasswordForm: View {
  let model: AppModel
  @State private var currentPassword = ""
  @State private var newPassword = ""

  private var inputIsValid: Bool {
    !currentPassword.isEmpty && !newPassword.isEmpty
  }

  var body: some View {
    PasswordColumn {
      NewPasswordFields(
        password: $newPassword,
        passwordLabel: "New password",
        onSubmit: changePassword,
        error: model.changeForm?.failure,
        currentPassword: $currentPassword
      )
      SubmitButton(
        title: "Change Password", isWorking: isWorking, isEnabled: inputIsValid,
        action: changePassword
      )
      .accessibilityIdentifier("ChangePasswordSubmit")
      ActionStatus(error: model.changeForm?.failure)
    }
  }

  private var isWorking: Bool {
    model.changeForm?.isWorking == true
  }

  /// The model closes the form when the change finishes: the sheet or the window goes, and these fields with it.
  private func changePassword() {
    guard inputIsValid, !isWorking else { return }
    let current = Password(currentPassword)
    let new = Password(newPassword)
    Task { await model.changePassword(current: current, new: new) }
  }
}

struct ChangePasswordSheet: View {
  let model: AppModel
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ScrollView {
        ChangePasswordForm(model: model)
      }
      .scrollBounceBehavior(.basedOnSize)
      .navigationTitle("Change Password")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          // A Cancel while the change runs would leave it to end behind a sheet already gone.
          Button("Cancel") { dismiss() }
            .disabled(model.changeForm?.isWorking == true)
        }
      }
    }
  }
}
