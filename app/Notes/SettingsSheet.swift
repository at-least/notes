import SwiftUI

/// Change Password: the current password, then the new password twice
/// (PLAN.md, Change Password). Plain VStack, not Form — see SetupView
/// for why.
struct SettingsSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmedPassword = ""
    @State private var errorMessage: String?

    private var inputIsValid: Bool {
        !newPassword.isEmpty && newPassword == confirmedPassword && !currentPassword.isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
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
                    if let errorMessage {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
                .padding(24)
                .frame(maxWidth: 480, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func changePassword() {
        guard inputIsValid, !model.isWorking else { return }
        Task {
            if let error = await model.changePassword(
                currentPassword: currentPassword, newPassword: newPassword
            ) {
                errorMessage = error
            } else {
                dismiss()
            }
        }
    }
}
