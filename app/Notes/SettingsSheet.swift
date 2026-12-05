import SwiftUI

/// Plain VStack, not Form — see SetupView for why. onSuccess runs after a
/// successful change: iOS's sheet dismisses, macOS's Settings window closes.
///
/// One shape whatever the session holds — the current password, then the
/// new one — since a form that replaces the password stands on the person
/// typing the current one, never on a password cached earlier in the
/// session. The typed passwords are the view's; the indicator and the
/// failure line are the model's, which clears the line before each attempt
/// and keeps a commit for the button to retry.
struct ChangePasswordForm: View {
    let model: AppModel
    let onSuccess: () -> Void
    @State private var currentPassword = ""
    @State private var newPassword = ""

    /// A kept commit is retried whatever the fields hold, and the button
    /// reads nothing; otherwise both passwords are typed.
    private var inputIsValid: Bool {
        model.hasPendingCommit || (!currentPassword.isEmpty && !newPassword.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // One task, one name: the sheet has no Settings layer around
            // the form — the list's button and the title both say Change
            // Password, as the submit button does. macOS's Settings window
            // has no title of its own, so the heading is the pane's name
            // there.
            #if os(macOS)
                Text("Change Password")
                    .font(.title2.weight(.semibold))
            #endif
            NewPasswordFields(
                password: $newPassword,
                passwordLabel: "New password",
                onSubmit: changePassword,
                error: model.changeFailure,
                currentPassword: $currentPassword
            )
            ActionStatus(error: model.changeFailure, isWorking: model.changeWorking)
            Button("Change Password") {
                changePassword()
            }
            // The form's submit: its label matches the list's button behind
            // the sheet, so tests and assistive tech query the task, not the
            // name. On iPhone it is the sheet's one action, so it is the
            // prominent button; macOS keeps the plain one its Settings
            // windows use.
            .accessibilityIdentifier("ChangePasswordSubmit")
            #if os(iOS)
                .buttonStyle(.borderedProminent)
            #endif
            .disabled(!inputIsValid || model.changeWorking)
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func changePassword() {
        guard inputIsValid, !model.changeWorking else { return }
        let current = currentPassword
        let new = newPassword
        Task {
            if await model.changePassword(current: current, new: new) {
                currentPassword = ""
                newPassword = ""
                onSuccess()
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
                // The form's own button is the sheet's one action. The bar's
                // button closes the sheet and applies nothing, so it is a cancel —
                // in that slot, which the platform styles and places as one.
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
