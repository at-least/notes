import SwiftUI

/// Plain VStack, not Form — see SetupView for why. onSuccess runs after a
/// successful change: iOS's sheet dismisses, macOS's Settings window closes.
struct ChangePasswordForm: View {
    let model: AppModel
    let onSuccess: () -> Void
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var errorMessage: String?

    private var inputIsValid: Bool {
        !newPassword.isEmpty && (model.hasSessionPassword || !currentPassword.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // One task, one name: the sheet has no Settings layer around
            // the form — the gear and the title both say Change Password,
            // as the submit button does. macOS's Settings window has no
            // title of its own, so the heading is the pane's name there.
            #if os(macOS)
                Text("Change Password")
                    .font(.title2.weight(.semibold))
            #endif
            NewPasswordFields(
                password: $newPassword,
                passwordLabel: "New password",
                onSubmit: changePassword,
                error: errorMessage,
                // The session's verified password is the current one: the
                // keyring check that changePassword runs verifies it all the
                // same, so retyping it adds nothing. A cache dropped under
                // the form (a stale-key sync) brings the field back.
                currentPassword: model.hasSessionPassword ? nil : $currentPassword
            )
            ActionStatus(error: errorMessage, isWorking: model.isWorking)
            Button("Change Password") {
                changePassword()
            }
            // The form's submit: its label matches the gear's behind the
            // sheet, so tests and assistive tech query the task, not the
            // name.
            .accessibilityIdentifier("ChangePasswordSubmit")
            .disabled(!inputIsValid || model.isWorking)
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func changePassword() {
        guard inputIsValid, !model.isWorking else { return }
        Task {
            // A second wrong password sets the same error: cleared first,
            // the change is seen and the form empties the field again.
            errorMessage = nil
            if model.hasSessionPassword {
                switch await model.changePassword(newPassword: newPassword) {
                case .done:
                    errorMessage = nil
                    currentPassword = ""
                    newPassword = ""
                    onSuccess()
                case .failed(let message):
                    errorMessage = message
                case .noSessionPassword:
                    // The cache dropped mid-call and nothing was sent; the
                    // form's current field is back (the drop re-rendered
                    // it). The flow's standing failure line says to try
                    // again.
                    errorMessage = Message.couldNotChangePassword
                case .noNote:
                    break  // unreachable: changePassword produces no .noNote
                }
            } else {
                switch await model.changePassword(
                    currentPassword: currentPassword, newPassword: newPassword
                ) {
                case .done:
                    errorMessage = nil
                    currentPassword = ""
                    newPassword = ""
                    onSuccess()
                case .failed(let message):
                    errorMessage = message
                case .noNote, .noSessionPassword:
                    break  // unreachable: the password was in hand
                }
            }
        }
    }
}

struct SettingsSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                ChangePasswordForm(model: model, onSuccess: { dismiss() })
            }
            .navigationTitle("Change Password")
            .toolbar {
                // The confirmation slot: Done is this sheet's one affirmative
                // action, not a cancel.
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
