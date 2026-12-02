import SwiftUI

/// Plain VStack, not Form — see SetupView for why. onSuccess runs after a
/// successful change: iOS's sheet dismisses, macOS's Settings window closes.
///
/// The typed passwords are the view's; the indicator and the failure line
/// are the model's, which clears the line before each attempt and keeps a
/// commit for the button to retry.
struct ChangePasswordForm: View {
    let model: AppModel
    let onSuccess: () -> Void
    @State private var currentPassword = ""
    @State private var newPassword = ""

    /// A kept commit is retried whatever the fields hold: the button is
    /// the retry, and it reads nothing (user 2026-12-02, 6b-6).
    private var inputIsValid: Bool {
        model.hasPendingCommit || (!newPassword.isEmpty && (model.hasVerifiedPassword || !currentPassword.isEmpty))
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
                error: model.changeFailure,
                // The session's verified password is the current one: the
                // keyring check that changePassword runs verifies it all the
                // same, so retyping it adds nothing. A cache dropped under
                // the form (a refused password, a stale-key sync) brings the
                // field back.
                currentPassword: model.hasVerifiedPassword ? nil : $currentPassword
            )
            ActionStatus(error: model.changeFailure, isWorking: model.changeWorking)
            Button("Change Password") {
                changePassword()
            }
            // The form's submit: its label matches the gear's behind the
            // sheet, so tests and assistive tech query the task, not the
            // name.
            .accessibilityIdentifier("ChangePasswordSubmit")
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
            if await model.changePassword(typedCurrent: current, new: new) {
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
                // The confirmation slot: Done is this sheet's one affirmative
                // action, not a cancel.
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
