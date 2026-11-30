import NotesAPI
import SwiftUI

#if canImport(AppKit)
    import AppKit
#endif

/// No setting (PLAN.md, App).
private let serverURL: URL = {
    guard let url = URL(string: "https://notes.example.com") else {
        preconditionFailure("the server URL literal is a valid URL")
    }
    return url
}()

@main
struct NotesApp: App {
    #if DEBUG
        /// The launch's UI-test hooks, parsed once per process.
        private static let uiTestHooks = UITestHooks.fromEnvironment()
    #endif
    @State private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // The model's dependencies are built here, the composition root:
        // below it nothing branches on the launch arguments.
        #if DEBUG
            let hooks = Self.uiTestHooks
            let api: NotesAPI
            if hooks.usesFakeAPI {
                // The temp store directory keys the fake's persisted state too.
                guard let directory = hooks.tempStoreDirectory else {
                    fatalError("\(UITestHooks.fakeAPIFlag) needs \(UITestHooks.tempStoreFlag) <path>")
                }
                api = FakeServerAPI(directory: directory)
            } else {
                api = URLSessionNotesAPI(baseURL: serverURL)
            }
            _model = State(
                initialValue: AppModel(
                    api: api,
                    storeDirectory: hooks.tempStoreDirectory,
                    keychain: .app(tempStoreSuffix: hooks.keychainServiceSuffix)
                )
            )
        #else
            _model = State(
                initialValue: AppModel(
                    api: URLSessionNotesAPI(baseURL: serverURL),
                    storeDirectory: nil,
                    keychain: .app(tempStoreSuffix: nil)
                )
            )
        #endif
    }

    var body: some Scene {
        #if os(macOS)
            // One window with an id of its own, not a WindowGroup: SwiftUI saves
            // a WindowGroup window under the root view's whole type, and after a
            // change to that type restoration finds no window and opens none
            // (the same trap another project hit; user 2026-11-23).
            Window("Notes", id: "main") { root }
                .windowResizability(.contentMinSize)
                .commands {
                    // New Note and Lock sit in the menu bar where macOS
                    // users reach for them; at narrow window widths the
                    // toolbar alone parks them in the ">>" overflow.
                    CommandGroup(replacing: .newItem) {
                        Button("New Note") {
                            model.startNewNote()
                        }
                        .keyboardShortcut("n")
                    }
                    CommandMenu("Note") {
                        Button("Lock Note") {
                            if let note = model.selectedNote {
                                model.lockPressed(for: note)
                            }
                        }
                        .keyboardShortcut("l")
                        .disabled(lockCommandUnavailable)
                    }
                }
            Settings { SettingsChangePassword(model: model) }
        #else
            WindowGroup { root }
        #endif
    }

    /// The Lock command is enabled exactly where the toolbar's Lock button
    /// is: a selected note that is either unlocked or open in the session.
    private var lockCommandUnavailable: Bool {
        guard let note = model.selectedNote else { return true }
        return note.isLocked && !model.isOpen(note.id)
    }

    private var root: some View {
        #if DEBUG
            let content = AppRootView(model: model, isUITestLaunch: Self.uiTestHooks.usesFakeAPI)
        #else
            let content = AppRootView(model: model, isUITestLaunch: false)
        #endif
        return
            content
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
    /// A UI-test launch; onAppear pulls the app to the front when it is.
    let isUITestLaunch: Bool

    var body: some View {
        Group {
            switch model.phase {
            case .checking:
                ProgressView()
            case .noConnection:
                // The short label carries the screen; the whole sentence
                // would render large and bold, out-shouting the errors that
                // need action. The state heals itself (the retry below), so
                // the description names that instead of ordering a retry.
                ContentUnavailableView {
                    Label("Can't Reach the Server", systemImage: "network.slash")
                } description: {
                    Text(Message.noConnectionScreen)
                }
                // The tailnet can come back without the app ever
                // deactivating, so appBecameActive alone may never fire:
                // recheck on a timer.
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
                    if isUITestLaunch {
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
