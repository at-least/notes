import SwiftUI

/// Plain VStack, not Form: on macOS 27.2 a WindowGroup whose content hosts
/// a Form fails to create its window (reproduced with a two-line swiftc
/// app), so the setup screen would never appear.
struct SetupView: View {
    let model: AppModel
    @State private var password = ""

    private var inputIsValid: Bool {
        !password.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            #if os(iOS)
                // The phase screens are the window's root on iOS: no
                // NavigationStack, so navigationTitle alone never renders.
                // macOS gets the title from navigationTitle, and the manual
                // Text would double it.
                Text("Set Up Notes")
                    .font(.title2.weight(.semibold))
            #endif
            Text("Create a password to encrypt your notes and unlock them on your other devices.")
            NewPasswordFields(
                password: $password,
                passwordLabel: "Password",
                onSubmit: beginSetup
            )
            ActionStatus(error: model.actionError, isWorking: model.isWorking)
            Button("Set Password") {
                beginSetup()
            }
            // The screen's one action: the prominent button, as every
            // password form's submit is on iPhone.
            #if os(iOS)
                .buttonStyle(.borderedProminent)
            #endif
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

/// The password fields setup and change-password share: one field with a
/// reveal toggle, not a verify field, plus the warning that the password is
/// the only way in — forgotten means the notes stay encrypted
/// (no recovery code).
struct NewPasswordFields: View {
    private enum Field {
        case currentPassword
        case password
    }

    @Binding var password: String
    private var currentPassword: Binding<String>? = nil
    private let passwordLabel: String
    private let onSubmit: () -> Void
    /// The flow's standing error line, shown by the caller's ActionStatus:
    /// a wrong-current-password failure clears the field here, everything
    /// else keeps the typing (a keyring changed on another device, no
    /// connection — what was typed is still what the user meant).
    private let error: Message?
    @State private var showsPassword = false
    @State private var showsCurrentPassword = false
    @FocusState private var focusedField: Field?

    init(
        password: Binding<String>,
        passwordLabel: String,
        onSubmit: @escaping () -> Void,
        error: Message? = nil,
        currentPassword: Binding<String>? = nil
    ) {
        _password = password
        self.currentPassword = currentPassword
        self.passwordLabel = passwordLabel
        self.onSubmit = onSubmit
        self.error = error
    }

    var body: some View {
        Group {
            if let currentPassword {
                Group {
                    if showsCurrentPassword {
                        TextField("Current password", text: currentPassword)
                    } else {
                        SecureField("Current password", text: currentPassword)
                    }
                }
                .focused($focusedField, equals: .currentPassword)
                .onSubmit {
                    focusedField = .password
                }
                .overlay(alignment: .trailing) {
                    PasswordRevealToggle(showsPassword: $showsCurrentPassword) {
                        focusedField = .currentPassword
                    }
                }
            }
            Group {
                if showsPassword {
                    TextField(passwordLabel, text: $password)
                } else {
                    SecureField(passwordLabel, text: $password)
                }
            }
            .focused($focusedField, equals: .password)
            .onSubmit(onSubmit)
            .overlay(alignment: .trailing) {
                PasswordRevealToggle(showsPassword: $showsPassword) {
                    focusedField = .password
                }
            }
            Text("If you forget this password, your notes can't be recovered.")
                .foregroundStyle(.secondary)
        }
        #if os(iOS)
            // Plain-VStack fields render borderless on iOS; the rounded
            // border is the field's own look on macOS.
            .textFieldStyle(.roundedBorder)
        #endif
        // Only the current field clears: the failure is about it, and the
        // new password is still what the user wants to change to. Setup
        // shares these fields with neither a current-password field nor an
        // error, so only Change Password's form reaches the clear.
        .onChange(of: error) { _, error in
            guard error?.clearsTypedPassword == true, let currentPassword else { return }
            currentPassword.wrappedValue = ""
            focusedField = .currentPassword
        }
        .onAppear {
            focusedField = currentPassword == nil ? .password : .currentPassword
        }
    }
}

/// The password field's reveal toggle: the eye that swaps the field view.
///
/// The swap drops focus, so the caller hands it back — typing continues
/// and the button never keeps it. The 44 pt frame makes the toggle land on
/// first tap.
struct PasswordRevealToggle: View {
    @Binding var showsPassword: Bool
    let refocus: () -> Void

    var body: some View {
        Button {
            showsPassword.toggle()
            refocus()
        } label: {
            Image(systemName: showsPassword ? "eye.slash" : "eye")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .padding(.trailing, 4)
        .accessibilityLabel(showsPassword ? "Hide Password" : "Show Password")
    }
}

struct ActionStatus: View {
    let error: Message?
    let isWorking: Bool

    var body: some View {
        if let error {
            Text(error.text)
                .foregroundStyle(.red)
        }
        if isWorking {
            ProgressView()
        }
    }
}
