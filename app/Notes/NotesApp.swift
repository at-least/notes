import SwiftUI

@main
struct NotesApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            AppRootView()
                .environment(model)
                .task { await model.start() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        model.triggerSync()
                    }
                }
        }
    }
}

struct AppRootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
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
            SetupView()
        case .setupRecovery(let recoveryCode):
            RecoveryCodeView(recoveryCode: recoveryCode)
        case .unlock:
            UnlockView()
        case .ready:
            ContentView()
        }
    }
}
