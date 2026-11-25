import SwiftUI

/// Change Password: the current password, then the new password twice
/// (PLAN.md, Change Password). Plain VStack, not Form — see SetupView
/// for why.
struct SettingsSheet: View {
    private enum Field {
        case currentPassword
        case newPassword
        case confirmedPassword
    }

    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmedPassword = ""
    @State private var errorMessage: String?
    @FocusState private var focusedField: Field?

    private var inputIsValid: Bool {
        !newPassword.isEmpty && newPassword == confirmedPassword && !currentPassword.isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Change Password")
                        .font(.headline)
                    SecureField("Current password", text: $currentPassword)
                        .focused($focusedField, equals: .currentPassword)
                        .onSubmit {
                            focusedField = .newPassword
                        }
                    SecureField("New password", text: $newPassword)
                        .focused($focusedField, equals: .newPassword)
                        .onSubmit {
                            focusedField = .confirmedPassword
                        }
                    SecureField("Verify", text: $confirmedPassword)
                        .focused($focusedField, equals: .confirmedPassword)
                        .onSubmit {
                            changePassword()
                        }
                    if !confirmedPassword.isEmpty && newPassword != confirmedPassword {
                        Text("Passwords do not match.")
                            .foregroundStyle(.secondary)
                    }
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
            .onAppear {
                focusedField = .currentPassword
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
