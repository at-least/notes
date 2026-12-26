import AppKit
import NotesCrypto
import NotesSync
import Testing

@testable import Notes

@MainActor
@Suite(.temporaryFolder)
struct QuitTests {
  /// The app's delegate, whose reply to AppKit is counted and not sent: AppKit's would end the tests' process.
  @MainActor
  private final class Quit {
    let delegate = QuitAfterTheWriting()
    private(set) var replies = 0

    init(of model: AppModel?) {
      delegate.model = model
      delegate.endTheProgram = { [unowned self] _ in replies += 1 }
    }

    func ask() -> NSApplication.TerminateReply {
      delegate.applicationShouldTerminate(NSApplication.shared)
    }
  }

  @Test
  func aQuitWithNothingToWriteEndsTheAppAtOnce() async throws {
    #expect(Quit(of: nil).ask() == .terminateNow, "an app whose store is not open does not quit")
    let notes = try await NotesOnAMac()
    _ = try await notes.note("A")
    let quit = Quit(of: notes.model)
    #expect(quit.ask() == .terminateNow)
    #expect(quit.replies == 0)
  }

  enum UnderWay: CaseIterable {
    case anAct, aLockPress, aPasswordChange
  }

  @Test(arguments: UnderWay.allCases)
  func aQuitOverWhatIsUnderWayEndsTheAppOnceThatHasEnded(_ underWay: UnderWay) async throws {
    let notes = try await NotesOnAMac()
    let id = try await notes.note("secret")
    let quit = Quit(of: notes.model)
    let release: () async -> Void
    switch underWay {
    case .anAct:
      let (held, goesOn) = AsyncStream.makeStream(of: Void.self)
      notes.model.act { for await _ in held {} }
      notes.model.editTyped(id: id, in: .plain, from: "secret", to: "secret, typed")
      release = { goesOn.finish() }
    case .aLockPress:
      await notes.derivations.close()
      notes.model.pressLock()
      try await waitUntil("the press's derivation") { await notes.derivations.heldCount == 1 }
      release = { await notes.derivations.open() }
    case .aPasswordChange:
      try await notes.lock()
      await notes.recordPuts.close()
      Task { await notes.model.changePassword(current: NotesOnAMac.password, new: "pw2") }
      try await waitUntil("the send of the new password") {
        await notes.recordPuts.heldCount == 1
      }
      release = { await notes.recordPuts.open() }
    }

    try #require(quit.ask() == .terminateLater, "the app ends at once over what is under way")
    // A reply that waited for nothing would come in the turns that this look at the store takes
    _ = try await notes.store.notes()
    #expect(quit.replies == 0, "the app ends over what is under way")
    await release()
    try await waitUntil("the reply") { quit.replies > 0 }
    switch underWay {
    case .anAct: #expect(try await notes.text(of: id) == "secret, typed")
    case .aLockPress: #expect(try await notes.lockedText(of: id) == "secret")
    case .aPasswordChange:
      #expect(try await notes.lockedText(of: id, under: "pw2") == "secret")
    }
    #expect(quit.replies == 1)
  }
}
