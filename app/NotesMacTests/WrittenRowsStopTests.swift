import NotesCrypto
import Testing

@testable import Notes
@testable import NotesSync

/// Here and not beside the session's other tests, as only a Mac's process can start the one that is to stop.
@Suite struct WrittenRowsStopTests {
  /// A list that took one of the two would show a content that the other write replaced.
  @Test func twoRowsOfOneNoteStopTheAppWithTheNotesIDAndNothingOfThem() async throws {
    let ended = await #expect(
      processExitsWith: .failure, observing: [\.standardErrorContent]
    ) {
      let id = "0b8f3f0e-6f0e-4f43-8a39-0d9a4c1f7a11"
      var session = Session()
      session.showWritten(
        [1, 2].map {
          Note(id: id, content: .text("tortoise"), updatedAt: $0, isWaiting: false)
        })
    }
    let said = String(decoding: try #require(ended).standardErrorContent, as: UTF8.self)
    #expect(
      said.contains("two of the rows written are of note 0b8f3f0e-6f0e-4f43-8a39-0d9a4c1f7a11"),
      "\(said)")
    #expect(!said.contains("tortoise"))
  }
}
