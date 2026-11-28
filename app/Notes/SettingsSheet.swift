import SwiftUI

/// Plain VStack, not Form — see SetupView for why. onSuccess runs after a
/// successful change: iOS's sheet dismisses, macOS's Settings window closes.
struct ChangePasswordForm: View {
    let model: AppModel
    var onSuccess: (() -> Void)? = nil
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var errorMessage: String?

    private var inputIsValid: Bool {
        !newPassword.isEmpty && !currentPassword.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            NewPasswordFields(
                password: $newPassword,
                currentPassword: $currentPassword,
                passwordLabel: "New password",
                onSubmit: changePassword
            )
            ActionStatus(error: errorMessage, isWorking: model.isWorking)
            Button("Change Password") {
                changePassword()
            }
            .disabled(!inputIsValid || model.isWorking)
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func changePassword() {
        guard inputIsValid, !model.isWorking else { return }
        Task {
            if let error = await model.changePassword(
                currentPassword: currentPassword, newPassword: newPassword
            ) {
                errorMessage = error
            } else {
                errorMessage = nil
                currentPassword = ""
                newPassword = ""
                onSuccess?()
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
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
