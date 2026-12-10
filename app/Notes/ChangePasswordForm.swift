import SwiftUI

/// A plain VStack, not Form: FormColumn says why.
struct ChangePasswordForm: View {
    let model: AppModel
    let onClose: () -> Void
    @State private var currentPassword = ""
    @State private var newPassword = ""

    private var inputIsValid: Bool {
        !currentPassword.isEmpty && !newPassword.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            NewPasswordFields(
                password: $newPassword,
                passwordLabel: "New password",
                onSubmit: changePassword,
                error: model.changeFailure,
                currentPassword: $currentPassword
            )
            SubmitButton(
                title: "Change Password", isWorking: model.isChangeRunning, isEnabled: inputIsValid, action: changePassword
            )
            .accessibilityIdentifier("ChangePasswordSubmit")
            ActionStatus(error: model.changeFailure)
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity)
        .onAppear { model.changePasswordFormOpened() }
        .onDisappear { model.changePasswordFormClosed() }
    }

    private func changePassword() {
        guard inputIsValid, !model.isChangeRunning else { return }
        let current = currentPassword
        let new = newPassword
        Task {
            if await model.changePassword(current: current, new: new) {
                currentPassword = ""
                newPassword = ""
                onClose()
            }
        }
    }
}

struct ChangePasswordSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                ChangePasswordForm(model: model, onClose: { dismiss() })
            }
            .navigationTitle("Change Password")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
