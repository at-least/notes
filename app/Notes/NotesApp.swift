import CryptoKit
import NotesAPI
import NotesSync
import SwiftUI
import os

#if canImport(AppKit)
  import AppKit
#else
  import UIKit
#endif

private let serverURL: URL = {
  do {
    return try ServerAddress.url(
      host: Bundle.main.object(forInfoDictionaryKey: ServerAddress.infoKey) as? String)
  } catch {
    fatalError("\(error)")
  }
}()

private let storeDirectory: URL = {
  guard
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
      .first
  else {
    fatalError("the system names no Application Support folder to keep the notes in")
  }
  return support.appendingPathComponent("com.newlix.notesapp", isDirectory: true)
}()

@main
struct NotesApp: App {
  #if DEBUG
    private static let launch = DebugLaunch(launchArguments: ProcessInfo.processInfo.arguments)
    private static var isUITestLaunch: Bool {
      if case .uiTest = launch { true } else { false }
    }

    /// What a launch opens the app on; nil for one that opens no store and asks no server.
    static func parts(for launch: DebugLaunch)
      -> (directory: URL, keychain: MasterKeychain, api: any NotesAPI, waits: Waits)?
    {
      switch launch {
      case .person:
        return (
          storeDirectory, MasterKeychain(tempStoreSuffix: nil),
          URLSessionNotesAPI(baseURL: serverURL), .standard
        )
      case .uiTest(let hooks):
        let keychain = MasterKeychain(tempStoreSuffix: hooks.keychainServiceSuffix)
        let api = FakeServerAPI(
          directory: hooks.tempStoreDirectory,
          masterKey: { () async throws(KeychainReadFailure) -> SymmetricKey? in
            try await keychain.masterKey()
          }
        )
        var waits = Waits.standard
        waits.undoOffer = hooks.undoOffer
        return (hooks.tempStoreDirectory, keychain, api, waits)
      case .unitTestHost, .uiTestWithoutStore:
        return nil
      }
    }
  #endif
  #if os(macOS)
    @NSApplicationDelegateAdaptor(QuitAfterTheWriting.self) private var quit
  #endif
  @State private var model: AppModel?
  private enum Opening {
    /// Not tried, under way (the window shows a progress indicator), or refused: Try Again alone tries more, so
    /// a window that appears again retries nothing by itself.
    case untried, underWay, refused
  }

  @State private var opening = Opening.untried
  #if DEBUG
    /// A second opening in this process sets no password up again: it would find the first one's.
    @State private var isUITestPasswordSetUp = false
  #endif
  @Environment(\.scenePhase) private var scenePhase

  /// Opens the store and makes the model, unless a model is made, an opening is under way or the app hosts the
  /// unit tests.
  @MainActor
  private func openModel() async {
    guard model == nil, opening != .underWay else { return }
    opening = .underWay
    let directory: URL
    let keychain: MasterKeychain
    let api: any NotesAPI
    let waits: Waits
    #if DEBUG
      guard let parts = Self.parts(for: Self.launch) else {
        // `opening` stays under way: the window keeps its progress indicator, and no later appearance opens
        Logger(subsystem: "com.newlix.notesapp", category: "store")
          .notice(
            "launched as \(String(describing: Self.launch), privacy: .public): no store is opened and no server is asked"
          )
        return
      }
      (directory, keychain, api, waits) = parts
    #else
      directory = storeDirectory
      keychain = MasterKeychain(tempStoreSuffix: nil)
      api = URLSessionNotesAPI(baseURL: serverURL)
      waits = .standard
    #endif
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let storePath = directory.appendingPathComponent("notes.sqlite")
      #if DEBUG
        // parts of its own, as another launch has
        if case .uiTest(let hooks) = Self.launch, let password = hooks.passwordToSetUp,
          !isUITestPasswordSetUp, let own = Self.parts(for: Self.launch)
        {
          do {
            try await UITestPasswordSetUp.run(
              password: password, storePath: storePath, keychain: own.keychain, api: own.api,
              waits: own.waits)
          } catch let failed as UITestPasswordSetUp.Failed {
            Logger(subsystem: "com.newlix.notesapp", category: "session")
              .error("\(failed.description, privacy: .public)")
            try Data(failed.description.utf8).write(
              to: directory.appendingPathComponent(UITestPasswordSetUp.failureFileName))
            opening = .refused
            return
          }
          isUITestPasswordSetUp = true
        }
      #endif
      let store = try await LocalStore.open(path: storePath)
      let made = AppModel(api: api, store: store, keychain: keychain, waits: waits)
      model = made
      #if os(macOS)
        quit.model = made
      #endif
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
      Window("Notes", id: "main") { root.focusedSceneValue(\.isNotesWindow, true) }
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
            DeleteNoteMenuItem(model: model)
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
          AppRootView(model: model, isUITestLaunch: Self.isUITestLaunch)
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
      guard let model else { return }
      if phase == .active {
        Task { await model.appBecameActive() }
      } else {
        #if os(iOS)
          model.finishWritingOutOfSight(askIOSForTime)
        #endif
      }
    }
  }
}

#if os(iOS)
  @MainActor
  private func askIOSForTime(_ isUp: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
    let log = Logger(subsystem: "com.newlix.notesapp", category: "store")
    let task = UIApplication.shared.beginBackgroundTask(
      withName: "what is left to write", expirationHandler: isUp)
    guard task != .invalid else {
      log.error("iOS gives no time out of sight, and something is left to write")
      return {}
    }
    log.info("the app leaves the screen with something left to write, and has iOS's time for it")
    return {
      log.info("iOS's time out of sight is given back")
      UIApplication.shared.endBackgroundTask(task)
    }
  }
#endif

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
      case .noConnection(_, says: let sentence):
        noConnectionView(says: sentence)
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
      #if DEBUG
        // A UI test spawns the app without system focus, and synthesized keystrokes then find no keyboard focus: the
        // app asks to be active, again half a second later until it is.
        .task {
          if isUITestLaunch { await activateUntilActive() }
        }
      #endif
    #endif
  }

  #if canImport(AppKit) && DEBUG
    @MainActor
    private func activateUntilActive() async {
      while !NSApp.isActive {
        NSApp.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .milliseconds(500))
      }
    }
  #endif

  private func noConnectionView(says sentence: Message) -> some View {
    ContentUnavailableView {
      Label(
        Decisions.noConnectionTitle(over: sentence).text,
        systemImage: "network.slash")
    } description: {
      Text(sentence.text)
    }
  }
}

#if os(macOS)
  /// AppKit ends the program as soon as it is asked to, over the writes still under way.
  private final class QuitAfterTheWriting: NSObject, NSApplicationDelegate {
    var model: AppModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
      guard let writing = model?.finishWritingBeforeQuit() else { return .terminateNow }
      Task {
        await writing.value
        sender.reply(toApplicationShouldTerminate: true)
      }
      return .terminateLater
    }
  }

  private let changePasswordWindowID = "change-password"

  extension FocusedValues {
    /// Set by the Notes window alone: there while that is the key window, and nil under another window or with the Notes
    /// window minimized or closed. A plain value, not the model (AppRootView says what an observable one did).
    @Entry fileprivate var isNotesWindow: Bool?
  }

  /// The menu is there whatever window is in front, and a delete whose Undo is out of sight is not offered.
  ///
  /// No key, and no onDeleteCommand, which answers the Delete key: a key held down is sent over and over, each delete
  /// selects the next note, and Undo brings the last one back alone.
  private struct DeleteNoteMenuItem: View {
    let model: AppModel?
    @FocusedValue(\.isNotesWindow) private var isNotesWindow

    var body: some View {
      Button("Delete Note") {
        model?.pressDeleteOfTheSelectedNote()
      }
      .disabled(isNotesWindow != true || model?.isDeleteNoteEnabled != true)
    }
  }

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
