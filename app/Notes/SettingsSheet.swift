import SwiftUI

/// The change-password form, shared by the iOS settings sheet and the macOS
/// Settings window. Plain VStack, not Form — see SetupView for why. On
/// success it clears the fields and calls `onSuccess`; the sheet dismisses,
/// the Settings window has nothing to do (the system closes it).
struct ChangePasswordForm: View {
    let model: AppModel
    let onSuccess: () -> Void
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmedPassword = ""
    @State private var errorMessage: String?

    private var inputIsValid: Bool {
        !newPassword.isEmpty && newPassword == confirmedPassword && !currentPassword.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Change Password")
                .font(.headline)
            NewPasswordFields(
                password: $newPassword,
                confirmedPassword: $confirmedPassword,
                currentPassword: $currentPassword,
                passwordLabel: "New password",
                onSubmitVerify: changePassword
            )
            Button("Change Password") {
                changePassword()
            }
            .disabled(!inputIsValid || model.isWorking)
            ActionStatus(error: errorMessage, isWorking: model.isWorking)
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
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
