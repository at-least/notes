import SwiftUI

/// Another device: the password unwraps the keyring and goes into the
/// Keychain (PLAN.md, Another device). Plain VStack, not Form — see
/// SetupView for why.
struct UnlockView: View {
    let model: AppModel
    @State private var password = ""
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SecureField("Password", text: $password)
                .focused($passwordFocused)
                .onSubmit {
                    unlock()
                }
            if let error = model.actionError {
                Text(error)
                    .foregroundStyle(.red)
            }
            if model.isWorking {
                ProgressView()
            }
            Button("Unlock") {
                unlock()
            }
            .disabled(password.isEmpty || model.isWorking)
        }
        .padding(32)
        .frame(maxWidth: 400)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Unlock Notes")
        .onAppear {
            passwordFocused = true
        }
    }

    private func unlock() {
        guard !password.isEmpty, !model.isWorking else { return }
        Task { await model.unlock(with: password) }
    }
}
