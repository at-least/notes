import SwiftUI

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
        Window("Notes", id: "main") {
            AppRootView(model: model)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        model.triggerSync()
                    }
                }
        }
        .windowResizability(.contentMinSize)
        #else
        WindowGroup {
            AppRootView(model: model)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        model.triggerSync()
                    }
                }
        }
        #endif
    }
}

// The model goes down by constructor, not by @Environment: on macOS 27.2 a
// scene whose view tree reads an @Observable out of the environment never
// gets its window (no window, no error, every launch; minimal repro in the
// stage log). @Observable tracks reads through the plain reference the same
// way, so nothing else changes.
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
                        Label("Connect to your tailnet to set up Notes.", systemImage: "network.slash")
                    } actions: {
                        Button("Retry") { Task { await model.retryConnection() } }
                    }
                case .setup:
                    SetupView(model: model)
                case .setupRecovery(let recoveryCode):
                    RecoveryCodeView(model: model, recoveryCode: recoveryCode)
                case .unlock:
                    UnlockView(model: model)
                case .ready:
                    ContentView(model: model)
                }
            }
            .task { await model.start() }
        }
    }
}
