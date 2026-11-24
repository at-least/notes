import NotesCrypto
import SwiftUI

/// Change Password (current password or recovery code, new password twice)
/// and the sync status (PLAN.md, App).
struct SettingsSheet: View {
    @Environment(AppModel.self) private var model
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
            Form {
                Section("Sync") {
                    if let status = model.statusText {
                        Text(status)
                    } else {
                        Text("Synced")
                    }
                }
                Section {
                    TextField("Current password or recovery code", text: $currentSecret)
                    SecureField("New password (at least 12 characters)", text: $newPassword)
                    SecureField("New password again", text: $confirmedPassword)
                } header: {
                    Text("Change Password")
                } footer: {
                    if !confirmedPassword.isEmpty && newPassword != confirmedPassword {
                        Text("Passwords do not match.")
                    }
                }
                Section {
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
                    }
                }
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
