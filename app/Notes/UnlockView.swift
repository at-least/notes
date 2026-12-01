import SwiftUI

struct PasswordPrompt: View {
    let prompt: String
    @Binding var password: String
    let error: String?
    let isWorking: Bool
    let buttonTitle: String
    let action: () -> Void
    @State private var showsPassword = false
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(prompt)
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
        // A wrong password leaves nothing worth keeping: the field clears
        // and takes focus back for the next attempt. Other failures (the
        // keyring changed on another device, no connection) say nothing
        // about the password, so the typing stays. The error line above
        // stands either way.
        .onChange(of: error) { _, error in
            guard error == Message.wrongPassword else { return }
            password = ""
            fieldFocused = true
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
                    // First unlock on this device: the password was made
                    // elsewhere, so the field says so rather than sitting
                    // bare.
                    : "Enter the password you created on your other device.",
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
