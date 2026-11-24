import SwiftUI

/// Another device: the password or the recovery code unwraps the keyring
/// and goes into the Keychain (PLAN.md, Another device).
struct UnlockView: View {
    @Environment(AppModel.self) private var model
    @State private var secret = ""

    var body: some View {
        Form {
            Section {
                TextField("Password or recovery code", text: $secret)
                    .disabled(model.isWorking)
            }
            Section {
                Button("Unlock") {
                    Task { await model.unlock(with: secret) }
                }
                .disabled(secret.isEmpty || model.isWorking)
            }
            if let error = model.actionError {
                Section {
                    Text(error)
                }
            }
        }
        .navigationTitle("Unlock Notes")
    }
}
