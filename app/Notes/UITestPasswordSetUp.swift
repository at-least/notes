import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import os

#if DEBUG
  /// The app's first launch, gone through without its screens, so that a UI test begins at the launch after it.
  enum UITestPasswordSetUp {
    struct Failed: Error, CustomStringConvertible {
      let description: String
    }

    /// Where `openModel` writes why the setup failed, in the test's folder: `launchWithPasswordSetUp()` reads it.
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
      await store.close()
      guard case .setup = first else {
        throw Failed(
          description:
            "\(failure): the app came to \(screen(first)) and not to the setup screen; the flag is for a store, a "
            + "fake server and a Keychain service that no launch has set up yet")
      }
      guard case .notes = end else {
        throw Failed(description: "\(failure): the setup ended on \(screen(end))")
      }
      Logger(subsystem: "com.newlix.notesapp", category: "session")
        .notice(
          "a password was set up for the UI test before the launch, in \(String(describing: ContinuousClock.now - began), privacy: .public)"
        )
    }

    private static let failure = "no password was set up for the UI test"

    private static func screen(_ route: Route) -> String {
      switch route {
      case .launching: "the launch's progress indicator"
      case .noConnection(let prompt, let sentence):
        "the no-connection screen (\(prompt.prompt.text)), which says: \(sentence.text)"
      case .setup(let form):
        "the setup screen (\(form.failure?.text ?? "which gives no reason"))"
      case .unlock(let prompt, _, _): "the unlock screen (\(prompt.prompt.text))"
      case .notes: "the notes"
      case .ending: "the end of a session"
      }
    }
  }
#endif
