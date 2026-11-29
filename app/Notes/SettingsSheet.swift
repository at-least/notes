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
        !newPassword.isEmpty && !currentPassword.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // One destination, one name: Settings is the destination (the
            // gear, the sheet's title), Change Password is the task this
            // form names — on the iOS sheet and the macOS Settings window
            // alike.
            Text("Change Password")
                .font(.title2.weight(.semibold))
            NewPasswordFields(
                password: $newPassword,
                passwordLabel: "New password",
                onSubmit: changePassword,
                currentPassword: $currentPassword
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
