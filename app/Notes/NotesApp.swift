import NotesAPI
import NotesSync
import SwiftUI
import os

#if canImport(AppKit)
    import AppKit
#endif

/// The one deployment's server: a constant, not a setting (PLAN.md, App).
private let serverURL: URL = {
    guard let url = URL(string: "https://notes.example.com") else {
        preconditionFailure("the server URL literal is a valid URL")
    }
    return url
}()

/// The store's folder, in the app container's Application Support folder
/// (on macOS ~/Library/Containers/…/Data/Library/Application Support).
private let storeDirectory: URL = {
    guard
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else {
        preconditionFailure("the user domain always has an Application Support folder")
    }
    return support.appendingPathComponent("Notes", isDirectory: true)
}()

@main
struct NotesApp: App {
    #if DEBUG
        private static let uiTestHooks = UITestHooks.fromEnvironment()
    #endif
    /// Nil while the local store will not open: the app shows its one screen
    /// for that, and Try Again opens the model afresh.
    @State private var model: AppModel?
    @Environment(\.scenePhase) private var scenePhase

    init() {
        _model = State(initialValue: Self.openModel())
    }

    /// Builds the model over its dependencies: the store's folder, the API
    /// and the keychain, each by the launch's UI-test hooks.
    @MainActor
    private static func openModel() -> AppModel? {
        #if DEBUG
            let hooks = uiTestHooks
            let directory = hooks.tempStoreDirectory ?? storeDirectory
            let keychain = MasterKeychain.app(tempStoreSuffix: hooks.keychainServiceSuffix)
            let api: NotesAPI
            if let tempStore = hooks.tempStoreDirectory {
                // The temp store directory keys the fake's persisted state too.
                api = FakeServerAPI(directory: tempStore, masterKey: { try keychain.masterKey() })
            } else {
                api = URLSessionNotesAPI(baseURL: serverURL)
            }
        #else
            let directory = storeDirectory
            let keychain = MasterKeychain.app(tempStoreSuffix: nil)
            let api = URLSessionNotesAPI(baseURL: serverURL)
        #endif
        do {
            return try AppModel(api: api, storeDirectory: directory, keychain: keychain)
        } catch {
            // The screen says that the store did not open, not why: why is
            // for the log, read on this device.
            Logger(subsystem: "com.newlix.notesapp", category: "store")
                .error("the local store did not open: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    var body: some Scene {
        #if os(macOS)
            // One window with an id of its own, not a WindowGroup: SwiftUI saves
            // a WindowGroup window under the root view's whole type, and after a
            // change to that type restoration finds no window and opens none.
            Window("Notes", id: "main") { root }
                .windowResizability(.contentMinSize)
                .commands {
                    // New Note and Lock Note sit in the menu bar where macOS
                    // users reach for them; at narrow window widths the
                    // toolbar alone parks them in the ">>" overflow.
                    CommandGroup(replacing: .newItem) {
                        Button("New Note") {
                            model?.newNote()
                        }
                        .keyboardShortcut("n")
                    }
                    CommandMenu("Note") {
                        Button("Lock Note") {
                            model?.pressLock()
                        }
                        .keyboardShortcut("l")
                        .disabled(model?.lockNoteEnabled != true)
                    }
                }
            Settings {
                if let model {
                    SettingsChangePassword(model: model)
                }
            }
        #else
            WindowGroup { root }
        #endif
    }

    private var root: some View {
        Group {
            if let model {
                #if DEBUG
                    AppRootView(model: model, isUITestLaunch: Self.uiTestHooks.usesFakeAPI)
                #else
                    AppRootView(model: model, isUITestLaunch: false)
                #endif
            } else {
                CantOpenNotesView { model = Self.openModel() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, let model {
                model.appBecameActive()
            }
        }
    }
}

/// The one screen while the local store will not open.
///
/// A store does not heal by itself, so there is no loop: the button re-runs
/// the open, and a store that opens brings the launch's routing with it.
private struct CantOpenNotesView: View {
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(Message.cantOpenNotes.text, systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text(Message.cantOpenNotesDetail.text)
        } actions: {
            Button(Message.tryAgain.text, action: retry)
                .accessibilityIdentifier("TryAgain")
        }
    }
}

// The model goes down by constructor, not by @Environment: on macOS 27.2 a
// scene whose view tree reads an @Observable out of the environment never
// gets its window (no window, no error, every launch). @Observable tracks
// reads through the plain reference the same way, so nothing else changes.
private struct AppRootView: View {
    let model: AppModel
    let isUITestLaunch: Bool

    var body: some View {
        Group {
            switch model.phase {
            case .checking:
                ProgressView()
            case .noConnection:
                noConnectionView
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

    @ViewBuilder
    private var noConnectionView: some View {
        // The short label carries the screen; the whole sentence
        // would render large and bold, out-shouting the errors that
        // need action. The state heals itself (the retry below), so
        // the description names that instead of ordering a retry.
        ContentUnavailableView {
            Label("Can't Reach the Server", systemImage: "network.slash")
        } description: {
            Text(Message.noConnectionScreen.text)
        }
        // The tailnet can come back without the app ever
        // deactivating, so appBecameActive alone may never fire:
        // recheck on a timer. A recheck leaves the phase on .noConnection
        // while it runs, so the screen stays mounted and the loop ends on
        // the retry that heals, or with the screen: its cancelled sleep
        // throws.
        .task {
            while case .noConnection = model.phase {
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    return
                }
                if case .noConnection = model.phase {
                    await model.retryConnection()
                }
            }
        }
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
