import SwiftUI

struct PasswordPrompt: View {
    let prompt: String
    @Binding var password: String
    let error: Message?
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
            #if os(iOS)
                .buttonStyle(.borderedProminent)
            #endif
            .disabled(password.isEmpty || isWorking)
        }
        .onChange(of: error) { _, error in
            guard error?.clearsTypedPassword == true else { return }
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

/// Plain VStack, not Form: SetupView says why.
struct UnlockView: View {
    let model: AppModel
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            #if os(iOS)
                // SetupView says why the screen states its own title on iOS.
                Text("Unlock Notes")
                    .font(.title2.weight(.semibold))
            #endif
            PasswordPrompt(
                prompt: model.unlockPrompt.text,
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
