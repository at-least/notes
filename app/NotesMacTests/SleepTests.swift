import Foundation
import Testing

@testable import Notes

@MainActor
@Suite(.temporaryFolder)
struct SleepTests {
  /// The task is cancelled before it runs, as a view's is that goes away in the launch's first second.
  @Test
  func aStartWhoseViewIsGoneEntersNoScreenAndTheNextOneStarts() async throws {
    let notes = try await NotesOnAMac(isStarted: false)
    let start = Task { await notes.model.start() }
    start.cancel()
    await start.value
    #expect(
      screenName(notes.model) == "launching", "the start went on though its task was cancelled")

    await notes.model.start()
    #expect(screenName(notes.model) == "setup")
  }

  private func screenName(_ model: AppModel) -> String {
    switch model.route {
    case .launching: "launching"
    case .setup: "setup"
    case .noConnection, .unlock, .notes, .ending: "another"
    }
  }

  @Test
  func theAskingForTheFrontEndsAtACancellation() async {
    var asks = 0
    let asking = Task { await askUntil({ asks >= 5 }, ask: { asks += 1 }) }
    asking.cancel()
    await asking.value
    #expect(asks == 0, "it went on asking though its task was cancelled")
  }
}
