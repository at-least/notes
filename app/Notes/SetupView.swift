import SwiftUI

/// First device: password twice uploads the keyring at base 0 (PLAN.md,
/// First device). The password is the only way in — forgotten means the
/// notes stay encrypted (user 2026-11-25: no recovery code).
///
/// Plain VStack, not Form: on macOS 27.2 a WindowGroup whose content hosts
/// a Form fails to create its window (reproduced with a two-line swiftc
/// app), so the setup screen would never appear.
struct SetupView: View {
    private enum Field {
        case password
        case confirmedPassword
    }

    let model: AppModel
    @State private var password = ""
    @State private var confirmedPassword = ""
    @FocusState private var focusedField: Field?

    private var inputIsValid: Bool {
        !password.isEmpty && password == confirmedPassword
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SecureField("Password", text: $password)
                .focused($focusedField, equals: .password)
                .onSubmit {
                    focusedField = .confirmedPassword
                }
            SecureField("Verify", text: $confirmedPassword)
                .focused($focusedField, equals: .confirmedPassword)
                .onSubmit {
                    beginSetup()
                }
            if !confirmedPassword.isEmpty && password != confirmedPassword {
                Text("Passwords do not match.")
                    .foregroundStyle(.secondary)
            }
            if let error = model.actionError {
                Text(error)
                    .foregroundStyle(.red)
            }
            if model.isWorking {
                ProgressView()
            }
            Button("Set Password") {
                beginSetup()
            }
            .disabled(!inputIsValid || model.isWorking)
        }
        .padding(32)
        .frame(maxWidth: 400)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Set Up Notes")
        .onAppear {
            focusedField = .password
        }
    }

    private func beginSetup() {
        guard inputIsValid, !model.isWorking else { return }
        Task { await model.beginSetup(password: password) }
    }
}
