import SwiftUI

/// First device: password twice uploads the keyring at base 0 (PLAN.md,
/// First device). The password is the only way in — forgotten means the
/// notes stay encrypted (user 2026-11-25: no recovery code).
///
/// Plain VStack, not Form: on macOS 27.2 a WindowGroup whose content hosts
/// a Form fails to create its window (reproduced with a two-line swiftc
/// app), so the setup screen would never appear.
struct SetupView: View {
    let model: AppModel
    @State private var password = ""
    @State private var confirmedPassword = ""

    private var inputIsValid: Bool {
        !password.isEmpty && password == confirmedPassword
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SecureField("Password", text: $password)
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
