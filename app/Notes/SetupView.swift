import SwiftUI

/// First device: password twice, then the recovery code, then the keyring
/// goes up at base 0 (PLAN.md, First device).
///
/// Plain VStack, not Form: on macOS 27.2 a WindowGroup whose content hosts
/// a Form fails to create its window (reproduced with a two-line swiftc
/// app), so the setup screen would never appear.
struct SetupView: View {
    let model: AppModel
    @State private var password = ""
    @State private var confirmedPassword = ""

    private var inputIsValid: Bool {
        password.count >= 12 && password == confirmedPassword
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SecureField("Password (at least 12 characters)", text: $password)
            SecureField("Password again", text: $confirmedPassword)
            if !confirmedPassword.isEmpty && password != confirmedPassword {
                Text("Passwords do not match.")
                    .foregroundStyle(.secondary)
            }
            if let error = model.actionError {
                Text(error)
                    .foregroundStyle(.secondary)
            }
            if model.isWorking {
                ProgressView()
            }
            Button("Continue") {
                Task { await model.beginSetup(password: password) }
            }
            .disabled(!inputIsValid || model.isWorking)
        }
        .padding(32)
        .frame(maxWidth: 400)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Set Up Notes")
    }
}

/// The recovery code is shown before anything is uploaded (PLAN.md,
/// First device). Nothing but "I Saved It" moves past this screen.
struct RecoveryCodeView: View {
    let model: AppModel
    let recoveryCode: String

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Write this code down. It unlocks Notes if you forget your password.")
                .foregroundStyle(.secondary)
            Text(recoveryCode)
                .font(.system(.title2, design: .monospaced))
                .textSelection(.enabled)
            if let error = model.actionError {
                Text(error)
                    .foregroundStyle(.secondary)
            }
            if model.isWorking {
                ProgressView()
            }
            Button("I Saved It") {
                Task { await model.confirmRecoverySaved() }
            }
            .disabled(model.isWorking)
        }
        .padding(32)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Recovery Code")
    }
}
