import SwiftUI

struct PasswordPrompt: View {
    /// nil: the caller renders no line above the field (UnlockView without a
    /// stale-key notice).
    let prompt: String?
    @Binding var password: String
    let error: String?
    let isWorking: Bool
    let buttonTitle: String
    let action: () -> Void
    @State private var showsPassword = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let prompt {
                Text(prompt)
            }
            Group {
                if showsPassword {
                    TextField("Password", text: $password)
                } else {
                    SecureField("Password", text: $password)
                }
            }
            .focused($fieldFocused)
            .onSubmit(submit)
            #if os(iOS)
                .textFieldStyle(.roundedBorder)
            #endif
            .overlay(alignment: .trailing) {
                PasswordRevealToggle(showsPassword: $showsPassword) {
                    fieldFocused = true
                }
            }
            ActionStatus(error: error, isWorking: isWorking)
            Button(buttonTitle) {
                submit()
            }
            .disabled(password.isEmpty || isWorking)
        }
        .onAppear {
            fieldFocused = true
        }
    }

    /// The keyboard can submit through the field even while the button is
    /// disabled, so the guard holds for both entries.
    private func submit() {
        guard !password.isEmpty, !isWorking else { return }
        action()
    }
}

/// Plain VStack, not Form — see SetupView for why.
struct UnlockView: View {
    let model: AppModel
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            #if os(iOS)
                // The title the screen states itself: the phase screens are
                // the window's root on iOS, no NavigationStack, so
                // navigationTitle alone never renders. macOS gets the title
                // from navigationTitle, and the manual Text would double it.
                Text("Unlock Notes")
                    .font(.title2.weight(.semibold))
            #endif
            PasswordPrompt(
                prompt: model.unlockAfterStaleKey
                    ? "Your password was changed on another device. Enter that password to continue."
                    : nil,
                password: $password,
                error: model.actionError,
                isWorking: model.isWorking,
                buttonTitle: "Unlock"
            ) {
                Task { await model.unlock(with: password) }
            }
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Unlock Notes")
    }
}
