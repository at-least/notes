import CryptoKit
import NotesAPI
import NotesSync
import SwiftUI
import os

#if canImport(AppKit)
    import AppKit
#endif

private let serverURL: URL = {
    guard let url = URL(string: "https://notes.example.com") else {
        preconditionFailure("the server URL literal is a valid URL")
    }
    return url
}()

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
        private static let uiTestHooks = UITestHooks(launchArguments: ProcessInfo.processInfo.arguments)
    #endif
    @State private var model: AppModel?
    private enum Opening {
        /// Not tried, under way (the window shows a progress indicator), or refused: Try Again alone tries more, so
        /// a window that appears again retries nothing by itself.
        case untried, underWay, refused
    }

    @State private var opening = Opening.untried
    @Environment(\.scenePhase) private var scenePhase

    /// Opens the store and makes the model, unless a model is made or an opening is under way.
    @MainActor
    private func openModel() async {
        guard model == nil, opening != .underWay else { return }
        opening = .underWay
        let directory: URL
        let keychain: MasterKeychain
        let api: NotesAPI
        #if DEBUG
            let hooks = Self.uiTestHooks
            directory = hooks?.tempStoreDirectory ?? storeDirectory
            keychain = MasterKeychain(tempStoreSuffix: hooks?.keychainServiceSuffix)
            if let tempStore = hooks?.tempStoreDirectory {
                api = FakeServerAPI(
                    directory: tempStore,
                    masterKey: { () throws(KeychainReadFailure) -> SymmetricKey? in try keychain.masterKey() })
            } else {
                api = URLSessionNotesAPI(baseURL: serverURL)
            }
        #else
            directory = storeDirectory
            keychain = MasterKeychain(tempStoreSuffix: nil)
            api = URLSessionNotesAPI(baseURL: serverURL)
        #endif
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let store = try await LocalStore.open(path: directory.appendingPathComponent("notes.sqlite"))
            model = AppModel(api: api, store: store, keychain: keychain)
        } catch is CancellationError {
            // The view went away mid-opening (a closed window): the next appearance opens again.
            opening = .untried
        } catch {
            Logger(subsystem: "com.newlix.notesapp", category: "store")
                .error("the local store did not open: \(String(describing: error), privacy: .public)")
            opening = .refused
        }
    }

    var body: some Scene {
        #if os(macOS)
            // A Window with an id of its own, not a WindowGroup: SwiftUI saves a WindowGroup window under the root
            // view's whole type, and after a change to that type restoration opens none.
            Window("Notes", id: "main") { root }
                .windowResizability(.contentMinSize)
                .commands {
                    CommandGroup(replacing: .newItem) {
                        Button("New Note") {
                            if let model {
                                model.act { await model.openNewNote() }
                            }
                        }
                        .keyboardShortcut("n")
                        .disabled(model?.isNewNoteEnabled != true)
                        Button("Lock Note") {
                            model?.pressLock()
                        }
                        .keyboardShortcut("l")
                        .disabled(model?.isLockNoteEnabled != true)
                    }
                    CommandGroup(replacing: .appSettings) {
                        ChangePasswordMenuItem()
                    }
                }
            // A Window, not Settings: macOS 27.2 keeps the stock "Settings…" item beside a replacement of its group
            // (measured 2026-12-10), and the app has one form, not a list of settings.
            Window("Change Password", id: changePasswordWindowID) {
                if let model {
                    ChangePasswordWindow(model: model)
                }
            }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)
            .commandsRemoved()
        #else
            WindowGroup { root }
        #endif
    }

    private var root: some View {
        Group {
            if let model {
                #if DEBUG
                    AppRootView(model: model, isUITestLaunch: Self.uiTestHooks != nil)
                #else
                    AppRootView(model: model, isUITestLaunch: false)
                #endif
            } else if opening == .refused {
                CantOpenNotesView { await openModel() }
            } else {
                ProgressView()
            }
        }
        .task {
            if opening == .untried {
                await openModel()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, let model {
                Task { await model.appBecameActive() }
            }
        }
    }
}

private struct CantOpenNotesView: View {
    let retry: @MainActor () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label(Message.cantOpenNotes.text, systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text(Message.cantOpenNotesDetail.text)
        } actions: {
            Button {
                Task { await retry() }
            } label: {
                Text(Message.tryAgain.text)
            }
            .accessibilityIdentifier("TryAgain")
        }
    }
}

// By constructor, not @Environment: on macOS 27.2 a scene whose view tree reads an @Observable out of the
// environment never gets its window (no error, every launch).
private struct AppRootView: View {
    let model: AppModel
    let isUITestLaunch: Bool

    var body: some View {
        Group {
            switch model.route {
            case .launching:
                ProgressView()
            case .noConnection:
                noConnectionView
            case .setup(let form):
                SetupView(model: model, form: form)
            case .unlock(let prompt, _, let form):
                UnlockView(model: model, prompt: prompt.prompt, form: form)
            case .notes, .ending:
                ContentView(model: model)
            }
        }
        .task { await model.start() }
        #if canImport(AppKit)
            .onAppear {
                #if DEBUG
                    // A UI test spawns the app without system focus, and synthesized keystrokes then find no keyboard
                    // focus; one activation races the test's first click, so it retries until active.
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
        ContentUnavailableView {
            Label("Can't Reach the Server", systemImage: "network.slash")
        } description: {
            Text(Message.noConnectionScreen.text)
        }
    }
}

#if os(macOS)
    private let changePasswordWindowID = "change-password"

    private struct ChangePasswordMenuItem: View {
        @Environment(\.openWindow) private var openWindow

        var body: some View {
            Button("Change Password…") { openWindow(id: changePasswordWindowID) }
                .keyboardShortcut(",")
        }
    }

    private struct ChangePasswordWindow: View {
        let model: AppModel
        @Environment(\.dismiss) private var dismiss

        private var pane: Decisions.ChangePasswordPane {
            Decisions.changePasswordPane(model.route)
        }

        var body: some View {
            Group {
                switch pane {
                case .form:
                    ChangePasswordForm(model: model)
                        .onAppear { model.openChangeForm() }
                        .onDisappear { model.closeChangeForm() }
                case .unavailable(let why):
                    ContentUnavailableView {
                        Label("Change Password", systemImage: "key")
                    } description: {
                        Text(why.text)
                    }
                    .frame(width: 400, height: 220)
                }
            }
            // The form goes with the notes screen, and with the change that finished: the model ends it.
            .onChange(of: pane == .form && model.changeForm?.isShown != false) { wasForm, isForm in
                if wasForm, !isForm {
                    dismiss()
                }
            }
        }
    }
#endif
