import SwiftUI

/// The shape of every password form.
///
/// A plain VStack, not Form: on macOS 27.2 (measured 2026-12-06) a WindowGroup whose content hosts a Form fails to
/// create its window (reproduced with a two-line swiftc app).
struct FormColumn<Content: View>: View {
    @ViewBuilder let content: Content

    private var column: some View {
        VStack(alignment: .leading, spacing: 16) {
            content
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        #if os(iOS)
            ScrollView {
                column
            }
            .scrollBounceBehavior(.basedOnSize)
        #else
            column
                .frame(maxHeight: .infinity, alignment: .top)
        #endif
    }
}

struct SetupView: View {
    let model: AppModel
    let form: FormState
    @State private var password = ""

    private var inputIsValid: Bool {
        !password.isEmpty
    }

    var body: some View {
        FormColumn {
            #if os(iOS)
                // With no NavigationStack on iOS navigationTitle never renders; on macOS it does, and this Text
                // would double it.
                Text("Set Up Notes")
                    .font(.title2.weight(.semibold))
            #endif
            Text("Create a password to encrypt your notes and unlock them on your other devices.")
            NewPasswordFields(
                password: $password,
                passwordLabel: "Password",
                onSubmit: beginSetup
            )
            SubmitButton(title: "Create Password", isWorking: form.isWorking, isEnabled: inputIsValid, action: beginSetup)
            ActionStatus(error: form.failure)
        }
        .navigationTitle("Set Up Notes")
    }

    private func beginSetup() {
        guard inputIsValid, !form.isWorking else { return }
        Task { await model.beginSetup(password: password) }
    }
}

struct NewPasswordFields: View {
    private enum Field {
        case currentPassword
        case password
    }

    @Binding var password: String
    private var currentPassword: Binding<String>? = nil
    private let passwordLabel: String
    private let onSubmit: () -> Void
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

/// Swapping the field view drops focus, so the caller hands it back; the 44 pt frame makes the toggle land on the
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

/// A form's submit.
///
/// A running submit shows its spinner in place of the label, and the form's sentence stands under the button: neither
/// moves it.
struct SubmitButton: View {
    let title: String
    let isWorking: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .opacity(isWorking ? 0 : 1)
                .overlay {
                    if isWorking {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
        }
        .accessibilityLabel(title)
        #if os(iOS)
            .buttonStyle(.borderedProminent)
        #endif
        .disabled(!isEnabled || isWorking)
    }
}

struct ActionStatus: View {
    let error: Message?
    var isWorking = false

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
