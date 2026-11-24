import SwiftUI

/// First device: password twice, then the recovery code, then the keyring
/// goes up at base 0 (PLAN.md, First device).
struct SetupView: View {
    @Environment(AppModel.self) private var model
    @State private var password = ""
    @State private var confirmedPassword = ""

    private var inputIsValid: Bool {
        password.count >= 12 && password == confirmedPassword
    }

    var body: some View {
        Form {
            Section {
                SecureField("Password (at least 12 characters)", text: $password)
                SecureField("Password again", text: $confirmedPassword)
            } footer: {
                if !confirmedPassword.isEmpty && password != confirmedPassword {
                    Text("Passwords do not match.")
                }
            }
            Section {
                Button("Continue") {
                    Task { await model.beginSetup(password: password) }
                }
                .disabled(!inputIsValid || model.isWorking)
            }
            if let error = model.actionError {
                Section {
                    Text(error)
                }
            }
        }
        .navigationTitle("Set Up Notes")
    }
}

/// The recovery code is shown before anything is uploaded (PLAN.md,
/// First device). Nothing but "I Saved It" moves past this screen.
struct RecoveryCodeView: View {
    @Environment(AppModel.self) private var model
    let recoveryCode: String

    var body: some View {
        Form {
            Section {
                Text(recoveryCode)
                    .font(.system(.title2, design: .monospaced))
                    .textSelection(.enabled)
            } header: {
                Text("Recovery code")
            } footer: {
                Text("Write this code down. It unlocks Notes if you forget your password.")
            }
            Section {
                Button("I Saved It") {
                    Task { await model.confirmRecoverySaved() }
                }
                .disabled(model.isWorking)
            }
            if let error = model.actionError {
                Section {
                    Text(error)
                }
            }
        }
        .navigationTitle("Recovery Code")
    }
}
