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
            Settings { SettingsChangePassword(model: model) }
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
private struct AppRootView: View {
    let model: AppModel

    var body: some View {
        Group {
            switch model.phase {
            case .checking:
                ProgressView()
            case .noConnection:
                ContentUnavailableView {
                    Label(Message.noConnection, systemImage: "network.slash")
                } actions: {
                    Button("Retry") { Task { await model.retryConnection() } }
                }
                // The tailnet can come back without the app ever
                // deactivating, so appBecameActive alone may never fire:
                // recheck on a timer. The Retry button stays for impatience.
                .task {
                    while case .noConnection = model.phase {
                        try? await Task.sleep(for: .seconds(5))
                        if case .noConnection = model.phase {
                            await model.retryConnection()
                        }
                    }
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
                    if UITestHooks.isFakeAPIRequested {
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

/// The macOS Settings scene's change-password form: closing the window is
/// the success signal — a cleared form alone is indistinguishable from a
/// reset. iOS's sheet dismisses through SettingsSheet's own onSuccess.
private struct SettingsChangePassword: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ChangePasswordForm(model: model, onSuccess: { dismiss() })
    }
}
