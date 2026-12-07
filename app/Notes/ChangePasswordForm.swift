import SwiftUI

/// A plain VStack, not Form: FormColumn says why.
struct ChangePasswordForm: View {
    let model: AppModel
    let onSuccess: () -> Void
    @State private var currentPassword = ""
    @State private var newPassword = ""

    private var inputIsValid: Bool {
        model.hasPendingCommit || (!currentPassword.isEmpty && !newPassword.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // macOS's Settings window has no title of its own, so the heading is the pane's name there.
            #if os(macOS)
                Text("Change Password")
                    .font(.title2.weight(.semibold))
            #endif
            // The button then retries the kept commit and reads nothing typed: fields would take typing that goes nowhere.
            if !model.hasPendingCommit {
                NewPasswordFields(
                    password: $newPassword,
                    passwordLabel: "New password",
                    onSubmit: changePassword,
                    error: model.changeFailure,
                    currentPassword: $currentPassword
                )
            }
            ActionStatus(error: model.changeFailure, isWorking: model.changeWorking)
            Button("Change Password") {
                changePassword()
            }
            .accessibilityIdentifier("ChangePasswordSubmit")
            #if os(iOS)
                .buttonStyle(.borderedProminent)
            #endif
            .disabled(!inputIsValid || model.changeWorking)
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity)
        // The form says when it stands and when it is gone, wherever it is built: the change's sentence is heard
        // only by a form that stands to hear it.
        .onAppear { model.changePasswordFormOpened() }
        .onDisappear { model.changePasswordFormClosed() }
    }

    private func changePassword() {
        guard inputIsValid, !model.changeWorking else { return }
        let current = currentPassword
        let new = newPassword
        Task {
            // The button is the kept commit's retry while one stands: it reads nothing typed.
            let closed =
                model.hasPendingCommit
                ? await model.retryKeptCommit()
                : await model.changePassword(current: current, new: new)
            if closed {
                currentPassword = ""
                newPassword = ""
                onSuccess()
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
                ChangePasswordForm(model: model, onSuccess: { dismiss() })
            }
            .navigationTitle("Change Password")
            // The form's own button is named the same: a large title would say it twice.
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
