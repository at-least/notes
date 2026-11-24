import SwiftUI

/// Change Password (current password or recovery code, new password twice)
/// and the sync status (PLAN.md, App). Plain VStack, not Form — see
/// SetupView for why.
struct SettingsSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var currentSecret = ""
    @State private var newPassword = ""
    @State private var confirmedPassword = ""
    @State private var errorMessage: String?

    private var inputIsValid: Bool {
        newPassword.count >= 12 && newPassword == confirmedPassword && !currentSecret.isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Sync")
                        .font(.headline)
                    Text(model.statusText ?? "Synced")
                    Text("Change Password")
                        .font(.headline)
                    TextField("Current password or recovery code", text: $currentSecret)
                    SecureField("New password (at least 12 characters)", text: $newPassword)
                    SecureField("New password again", text: $confirmedPassword)
                    if !confirmedPassword.isEmpty && newPassword != confirmedPassword {
                        Text("Passwords do not match.")
                            .foregroundStyle(.secondary)
                    }
                    Button("Change Password") {
                        Task {
                            if let error = await model.changePassword(
                                secret: currentSecret, newPassword: newPassword
                            ) {
                                errorMessage = error
                            } else {
                                dismiss()
                            }
                        }
                    }
                    .disabled(!inputIsValid || model.isWorking)
                    if let errorMessage {
                        Text(errorMessage)
                            .foregroundStyle(.secondary)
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
}
