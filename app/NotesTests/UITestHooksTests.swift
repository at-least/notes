import Foundation
import NotesCrypto
import NotesLog
import Testing

@testable import Notes_iOS

@Suite
struct UITestHooksTests {
  private let plainLaunch = [
    "/Applications/Notes.app/Notes", "-ApplePersistenceIgnoreState", "YES",
  ]

  @Test
  func theFlagAndAPathGiveTheStoreOfItsOwnAndTheKeychainSuffixOfItsOwn() throws {
    let hooks = try #require(
      UITestHooks(launchArguments: plainLaunch + ["-uitest-temp-store", "/tmp/notes-ui-test"]))

    #expect(
      hooks.tempStoreDirectory == URL(fileURLWithPath: "/tmp/notes-ui-test", isDirectory: true))
    #expect(hooks.keychainServiceSuffix == ".notes-ui-test")
  }

  @Test
  func aPlainLaunchNamesNoStore() {
    #expect(UITestHooks(launchArguments: plainLaunch) == nil)
  }

  @Test
  func theFlagWithNoPathNamesNoStore() {
    #expect(UITestHooks(launchArguments: plainLaunch + ["-uitest-temp-store"]) == nil)
  }

  @Test
  func theUndoOfferStaysUnlessATestAsksForItsEnd() throws {
    let given = plainLaunch + ["-uitest-temp-store", "/tmp/notes-ui-test"]
    let staying = try #require(UITestHooks(launchArguments: given))
    let ending = try #require(
      UITestHooks(launchArguments: given + ["-uitest-undo-offer-ends"]))

    #expect(staying.undoOffer >= .seconds(3_600), "a test presses Undo against the app's clock")
    #expect(
      ending.undoOffer == .seconds(20),
      "the test waits 30 s for its end, and a slow look takes seconds")
  }

  @Test
  func aPasswordIsSetUpBeforeTheLaunchOnlyWhenATestGivesOne() throws {
    let first = plainLaunch + ["-uitest-temp-store", "/tmp/notes-ui-test"]
    let given = first + ["-uitest-password-set-up", "bridge lantern cactus"]

    #expect(try #require(UITestHooks(launchArguments: first)).passwordToSetUp == nil)
    #expect(
      try #require(UITestHooks(launchArguments: given)).passwordToSetUp
        == "bridge lantern cactus")
  }

  /// The file is what the test shows; the log is all there is where it cannot be written.
  @Test(.temporaryFolder, arguments: [true, false])
  func whyNoPasswordWasSetUpIsInTheLogWhetherOrNotItsFileIsWritten(theFolderIsThere: Bool)
    async throws
  {
    let folder = try TemporaryFolder.ofThisTest().url
    let directory = theFolderIsThere ? folder : folder.appendingPathComponent("missing")
    let file = directory.appendingPathComponent(UITestPasswordSetUp.failureFileName)
    let log = SystemLog(of: "session")

    UITestPasswordSetUp.say(.init(why: "the reason \(theFolderIsThere)"), in: directory)

    let lines = try await log.linesSoFar().filter { $0.contains(file.path) }
    #expect(lines.first == "the reason \(theFolderIsThere); the test reads this in \(file.path)")
    #expect(lines.count == (theFolderIsThere ? 1 : 2), "\(lines)")
    #expect(
      (try? String(contentsOf: file, encoding: .utf8))
        == (theFolderIsThere ? "the reason true" : nil))
  }
}
