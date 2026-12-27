import Foundation
import NotesAPI
import NotesCrypto
import NotesLog
import NotesSync

#if DEBUG
  /// The app's first launch, gone through without its screens, so that a UI test begins at the launch after it.
  enum UITestPasswordSetUp {
    struct Failed: Error {
      let why: LogLine
    }

    /// Where `say` writes why the setup failed, in the test's folder: `launchWithPasswordSetUp()` reads it.
    static let failureFileName = "password-set-up-failed.txt"

    /// Sets `password` up as the setup screen's button does, then closes the store: what the next opening finds is what
    /// the app itself left, and its session holds no password.
    @MainActor
    static func run(
      password: Password, storePath: URL, keychain: MasterKeychain, api: any NotesAPI, waits: Waits
    ) async throws {
      let began = ContinuousClock.now
      let store = try await LocalStore.open(path: storePath)
      let model = AppModel(api: api, store: store, keychain: keychain, waits: waits)
      await model.start()
      let first = model.route
      if case .setup = first {
        await model.beginSetup(password: password)
      }
      let end = model.route
      guard await store.close() else {
        throw Failed(
          why: "\(failure): the store was not closed, and the log of the category store says why")
      }
      guard case .setup = first else {
        throw Failed(
          why:
            "\(failure): the app came to \(screen(first)) and not to the setup screen; the flag is for a store, a fake server and a Keychain service that no launch has set up yet"
        )
      }
      guard case .notes = end else {
        throw Failed(why: "\(failure): the setup ended on \(screen(end))")
      }
      Log(.session)
        .log(
          "a password was set up for the UI test before the launch, in \(ContinuousClock.now - began)"
        )
    }

    /// Says in the log why the setup failed, and then in the file that the test reads. A file that is not written is a
    /// line of its own: the reason is in the log by then.
    static func say(_ failed: Failed, in directory: URL) {
      let file = directory.appendingPathComponent(failureFileName)
      let log = Log(.session)
      log.error("\(failed.why); the test reads this in \(path: file)")
      do {
        try Data(failed.why.description.utf8).write(to: file)
      } catch {
        log.error("why no password was set up was not written to \(path: file): \(error)")
      }
    }

    private static let failure: LogLine = "no password was set up for the UI test"

    private static func screen(_ route: Route) -> LogLine {
      switch route {
      case .launching: "the launch's progress indicator"
      case .noConnection(_, let sentence): "the no-connection screen (\(cause(sentence)))"
      case .setup(let form):
        "the setup screen (\(form.failure.map(cause) ?? "which gives no reason"))"
      case .unlock(let prompt, _, let form):
        "the unlock screen (\((form.failure ?? prompt.keychainFailure).map(cause) ?? "which gives no reason"))"
      case .notes: "the notes"
      case .ending: "the end of a session"
      }
    }

    /// What the sentences mean that a setup can end on.
    private static func cause(_ sentence: Message) -> LogLine {
      switch sentence {
      case .noConnection, .noConnectionScreen: "the server is out of reach"
      case .otherForm: "the server is of another form"
      case .couldNotSetUp: "the setup failed, by an error that the log has"
      case .keyringUnusable: "the record is unusable"
      case .wrongPassword: "the server has a record of another password"
      case .unlockKeychainUnreadable: "the Keychain was not read"
      default: "a message that has no name in the log"
      }
    }
  }
#endif
