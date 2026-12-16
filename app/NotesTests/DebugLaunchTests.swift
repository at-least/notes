import Foundation
import Testing

@testable import Notes_iOS

@Suite
struct DebugLaunchTests {
  /// The launch that hosts the tests is asked itself: started as a person's, it opens the real store and asks the
  /// real server while the tests run.
  @Test
  func theseTestsRunInAnAppThatAsksNoServer() {
    #expect(
      DebugLaunch(launchArguments: ProcessInfo.processInfo.arguments) == .unitTestHost,
      """
      the app these tests run in was started as a person starts it, and asks the real server: run them with the \
      scheme Notes-iOS, whose test action in app/project.yml gives commandLineArguments "-unit-test-host": true
      """)
  }

  @Test @MainActor
  func theUnitTestsHostOpensNoStoreAndHasNoServer() {
    if let parts = NotesApp.parts(for: .unitTestHost) {
      Issue.record("the unit tests' host opens \(parts.directory.path) and asks \(parts.api)")
    }
  }

  @Test @MainActor
  func aUITestHasTheFakeServerAndItsOwnStore() throws {
    let hooks = try #require(
      UITestHooks(launchArguments: ["-uitest-temp-store", "/tmp/notes-ui-test"]))
    let parts = try #require(NotesApp.parts(for: .uiTest(hooks)))

    #expect(parts.api is FakeServerAPI)
    #expect(parts.directory == hooks.tempStoreDirectory)
    #expect(parts.waits.undoOffer == hooks.undoOffer)
  }

  @Test(arguments: [
    ["-uitest-temp-store"], ["-uitest-undo-offer-ends"], ["-uitest-password-set-up", "pw"],
  ]) @MainActor
  func aUITestsFlagWithoutItsStoreAsksNoServer(flags: [String]) {
    let launch = DebugLaunch(launchArguments: ["Notes"] + flags)

    #expect(launch == .uiTestWithoutStore)
    #expect(
      NotesApp.parts(for: launch) == nil, "it opens the person's store and asks the real server")
  }

  @Test
  func aPlainLaunchIsAPersons() {
    #expect(DebugLaunch(launchArguments: ["/Applications/Notes.app/Notes"]) == .person)
  }

  @Test
  func aUITestsLaunchHasItsHooks() throws {
    let arguments = ["Notes", "-uitest-temp-store", "/tmp/notes-ui-test"]
    let hooks = try #require(UITestHooks(launchArguments: arguments))

    #expect(DebugLaunch(launchArguments: arguments) == .uiTest(hooks))
  }

  @Test
  func bothFlagsAreTheUnitTestsHost() {
    let arguments = ["Notes", "-uitest-temp-store", "/tmp/notes-ui-test", "-unit-test-host"]

    #expect(DebugLaunch(launchArguments: arguments) == .unitTestHost)
  }
}
