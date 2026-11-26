import SwiftUI

/// The one password field the unlock and lock screens share: an optional
/// explanation line above it, a field focused on appear, an error/working
/// status, and the action button. Locking and unlocking need exactly this
/// shape, so each caller keeps only its action and dismissal behavior.
struct PasswordPrompt: View {
    let prompt: String?
    @Binding var password: String
    let error: String?
    let isWorking: Bool
    let buttonTitle: String
    let action: () -> Void
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let prompt {
                Text(prompt)
            }
            SecureField("Password", text: $password)
                .focused($fieldFocused)
                .onSubmit(action)
            ActionStatus(error: error, isWorking: isWorking)
            Button(buttonTitle) {
                action()
            }
            .disabled(password.isEmpty || isWorking)
        }
        .onAppear {
            fieldFocused = true
        }
    }
}

/// Plain VStack, not Form — see SetupView for why.
struct UnlockView: View {
    let model: AppModel
    @State private var password = ""

    var body: some View {
        PasswordPrompt(
            prompt: nil,
            password: $password,
            error: model.actionError,
            isWorking: model.isWorking,
            buttonTitle: "Unlock"
        ) {
            guard !password.isEmpty, !model.isWorking else { return }
            Task { await model.unlock(with: password) }
        }
        .padding(24)
        .frame(maxWidth: 400)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Unlock Notes")
    }
}
