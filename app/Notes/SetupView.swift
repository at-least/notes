import SwiftUI

/// The password is the only way in — forgotten means the notes stay
/// encrypted (user 2026-11-25: no recovery code).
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
            NewPasswordFields(
                password: $password,
                confirmedPassword: $confirmedPassword,
                passwordLabel: "Password",
                onSubmitVerify: beginSetup
            )
            Text("If you forget this password, your notes can't be recovered.")
                .foregroundStyle(.secondary)
            ActionStatus(error: model.actionError, isWorking: model.isWorking)
            Button("Set Password") {
                beginSetup()
            }
            .disabled(!inputIsValid || model.isWorking)
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Set Up Notes")
    }

    private func beginSetup() {
        guard inputIsValid, !model.isWorking else { return }
        Task { await model.beginSetup(password: password) }
    }
}

/// The password fields setup and change-password share.
struct NewPasswordFields: View {
    private enum Field {
        case currentPassword
        case password
        case verify
    }

    @Binding var password: String
    @Binding var confirmedPassword: String
    private var currentPassword: Binding<String>? = nil
    private let passwordLabel: String
    private let onSubmitVerify: () -> Void
    @FocusState private var focusedField: Field?

    init(
        password: Binding<String>,
        confirmedPassword: Binding<String>,
        currentPassword: Binding<String>? = nil,
        passwordLabel: String,
        onSubmitVerify: @escaping () -> Void
    ) {
        _password = password
        _confirmedPassword = confirmedPassword
        self.currentPassword = currentPassword
        self.passwordLabel = passwordLabel
        self.onSubmitVerify = onSubmitVerify
    }

    var body: some View {
        Group {
            if let currentPassword {
                SecureField("Current password", text: currentPassword)
                    .focused($focusedField, equals: .currentPassword)
                    .onSubmit {
                        focusedField = .password
                    }
            }
            SecureField(passwordLabel, text: $password)
                .focused($focusedField, equals: .password)
                .onSubmit {
                    focusedField = .verify
                }
            SecureField("Verify", text: $confirmedPassword)
                .focused($focusedField, equals: .verify)
                .onSubmit(onSubmitVerify)
            if !confirmedPassword.isEmpty && password != confirmedPassword {
                Text("Passwords do not match.")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            focusedField = currentPassword == nil ? .password : .currentPassword
        }
    }
}

struct ActionStatus: View {
    let error: String?
    let isWorking: Bool

    var body: some View {
        if let error {
            Text(error)
                .foregroundStyle(.red)
        }
        if isWorking {
            ProgressView()
        }
    }
}
