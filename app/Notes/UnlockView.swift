import SwiftUI

/// Another device: the password or the recovery code unwraps the keyring
/// and goes into the Keychain (PLAN.md, Another device). Plain VStack, not
/// Form — see SetupView for why.
struct UnlockView: View {
    let model: AppModel
    @State private var secret = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            TextField("Password or recovery code", text: $secret)
            if let error = model.actionError {
                Text(error)
                    .foregroundStyle(.secondary)
            }
            if model.isWorking {
                ProgressView()
            }
            Button("Unlock") {
                Task { await model.unlock(with: secret) }
            }
            .disabled(secret.isEmpty || model.isWorking)
        }
        .padding(32)
        .frame(maxWidth: 400)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Unlock Notes")
    }
}
