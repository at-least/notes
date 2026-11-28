import SwiftUI

/// Shared by the iOS settings sheet and the macOS Settings window. Plain
/// VStack, not Form — see SetupView for why. The system closes the macOS
/// Settings window itself, so that scene passes no onSuccess (nil).
struct ChangePasswordForm: View {
    let model: AppModel
    var onSuccess: (() -> Void)? = nil
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmedPassword = ""
    @State private var errorMessage: String?

    private var inputIsValid: Bool {
        !newPassword.isEmpty && newPassword == confirmedPassword && !currentPassword.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            NewPasswordFields(
                password: $newPassword,
                confirmedPassword: $confirmedPassword,
                currentPassword: $currentPassword,
                passwordLabel: "New password",
                onSubmitVerify: changePassword
            )
            Text("If you forget this password, your notes can't be recovered.")
                .foregroundStyle(.secondary)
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
                confirmedPassword = ""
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
