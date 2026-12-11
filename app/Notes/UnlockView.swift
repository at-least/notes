import SwiftUI

struct PasswordPrompt: View {
    let prompt: String
    @Binding var password: String
    let error: Message?
    let isWorking: Bool
    let buttonTitle: String
    let action: () -> Void
    @State private var showsPassword = false
    @FocusState private var isFieldFocused: Bool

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
            .focused($isFieldFocused)
            .onSubmit(submit)
            #if os(iOS)
                .textFieldStyle(.roundedBorder)
            #endif
            .overlay(alignment: .trailing) {
                PasswordRevealToggle(showsPassword: $showsPassword) {
                    isFieldFocused = true
                }
            }
            SubmitButton(title: buttonTitle, isWorking: isWorking, isEnabled: !password.isEmpty, action: submit)
            ActionStatus(error: error)
        }
        .onChange(of: error) { _, error in
            guard error?.clearsTypedPassword == true else { return }
            password = ""
            isFieldFocused = true
        }
        .onAppear {
            isFieldFocused = true
        }
    }

    /// The keyboard can submit through the field even while the button is
    /// disabled, so the guard holds for both entries.
    private func submit() {
        guard !password.isEmpty, !isWorking else { return }
        action()
    }
}

struct UnlockView: View {
    let model: AppModel
    let prompt: Message
    let form: FormState
    @State private var password = ""

    var body: some View {
        FormColumn {
            #if os(iOS)
                // SetupView says why the screen states its own title on iOS.
                Text("Unlock Notes")
                    .font(.title2.weight(.semibold))
            #endif
            PasswordPrompt(
                prompt: prompt.text,
                password: $password,
                error: form.failure,
                isWorking: form.isWorking,
                buttonTitle: "Unlock"
            ) {
                Task { await model.unlock(with: password) }
            }
        }
        .navigationTitle("Unlock Notes")
    }
}
