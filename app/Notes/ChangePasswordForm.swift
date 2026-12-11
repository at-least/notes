import SwiftUI

/// A plain VStack, not Form: FormColumn says why.
struct ChangePasswordForm: View {
    let model: AppModel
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
                error: model.changeForm?.failure,
                currentPassword: $currentPassword
            )
            SubmitButton(
                title: "Change Password", isWorking: isWorking, isEnabled: inputIsValid, action: changePassword
            )
            .accessibilityIdentifier("ChangePasswordSubmit")
            ActionStatus(error: model.changeForm?.failure)
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private var isWorking: Bool {
        model.changeForm?.isWorking == true
    }

    /// The model closes the form when the change finishes: the sheet or the window goes, and these fields with it.
    private func changePassword() {
        guard inputIsValid, !isWorking else { return }
        let current = currentPassword
        let new = newPassword
        Task { await model.changePassword(current: current, new: new) }
    }
}

struct ChangePasswordSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                ChangePasswordForm(model: model)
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
