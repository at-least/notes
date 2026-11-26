import SwiftUI

#if canImport(AppKit)
    import AppKit
#endif

@main
struct NotesApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        #if os(macOS)
            // One window with an id of its own, not a WindowGroup: SwiftUI saves
            // a WindowGroup window under the root view's whole type, and after a
            // change to that type restoration finds no window and opens none
            // (the same trap another project hit; user 2026-11-23).
            Window("Notes", id: "main") { root }
                .windowResizability(.contentMinSize)
            Settings { SettingsContent(model: model) }
        #else
            WindowGroup { root }
        #endif
    }

    private var root: some View {
        AppRootView(model: model)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    model.appBecameActive()
                }
            }
    }
}

// The model goes down by constructor, not by @Environment: on macOS 27.2 a
// scene whose view tree reads an @Observable out of the environment never
// gets its window (no window, no error, every launch). @Observable tracks
// reads through the plain reference the same way, so nothing else changes.
struct AppRootView: View {
    let model: AppModel

    var body: some View {
        Group {
            Group {
                switch model.phase {
                case .checking:
                    ProgressView()
                case .noConnection:
                    ContentUnavailableView {
                        Label(
                            "Notes can't reach the server. Connect to your tailnet and try again.",
                            systemImage: "network.slash"
                        )
                    } actions: {
                        Button("Retry") { Task { await model.retryConnection() } }
                    }
                case .setup:
                    SetupView(model: model)
                case .unlock:
                    UnlockView(model: model)
                case .ready:
                    ContentView(model: model)
                }
            }
            .task { await model.start() }
            #if canImport(AppKit)
                .onAppear {
                    #if DEBUG
                        // A UI test spawns the app without system focus and synthesized
                        // keystrokes then find no keyboard focus; the app pulls itself
                        // to the front (an app may always activate itself). One attempt
                        // races the test's first click, so retry until active.
                        if UITestHooks.fakeAPIRequested {
                            func activate() {
                                if NSApp.isActive { return }
                                NSApp.activate(ignoringOtherApps: true)
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { activate() }
                            }
                            activate()
                        }
                    #endif
                }
            #endif
        }
    }
}

/// The change-password form in the macOS Settings window (the system closes
/// the window, so no Done button). Plain VStack, not Form — see SetupView
/// for why. The same @State trio lives in SettingsSheet: duplicating ~30
/// lines was accepted over a shared view no file owns cleanly.
struct SettingsContent: View {
    let model: AppModel
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmedPassword = ""
    @State private var errorMessage: String?

    private var inputIsValid: Bool {
        !newPassword.isEmpty && newPassword == confirmedPassword && !currentPassword.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Change Password")
                .font(.headline)
            NewPasswordFields(
                password: $newPassword,
                confirmedPassword: $confirmedPassword,
                currentPassword: $currentPassword,
                passwordLabel: "New password",
                onSubmitVerify: changePassword
            )
            Button("Change Password") {
                changePassword()
            }
            .disabled(!inputIsValid || model.isWorking)
            ActionStatus(error: errorMessage, isWorking: model.isWorking)
        }
        .padding(24)
        .frame(maxWidth: 400, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func changePassword() {
        guard inputIsValid, !model.isWorking else { return }
        Task {
            if let error = await model.changePassword(
                currentPassword: currentPassword, newPassword: newPassword
            ) {
                errorMessage = error
            } else {
                errorMessage = nil
                currentPassword = ""
                newPassword = ""
                confirmedPassword = ""
            }
        }
    }
}
