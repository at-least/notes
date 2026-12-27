import Foundation
import NotesLog
import NotesSyncTestSupport
import OneSQLite
import Testing

@testable import NotesAPI
@testable import NotesSync

/// Three times as much as an answer may have, and then it ends: a reader that takes it all fails too, and soon.
@Test(.timeLimit(.minutes(1)))
func aBodyOverTheMostIsRefusedAsItComesAndItsReadingIsStopped() async throws {
  let most = URLSessionNotesAPI.mostBytesOfAnAnswer
  let piece = Data(repeating: UInt8(ascii: " "), count: 1 << 16)
  let server = try LocalServer(pieces: Array(repeating: piece, count: 3 * most / piece.count))
  defer { await server.end() }
  let api = URLSessionNotesAPI(baseURL: try await server.start())

  let error = await #expect(throws: NotesAPIError.self) { try await api.changes(since: 0) }

  guard case .refusedAnswer(.tooLarge(let bound, let came)) = error else {
    Issue.record(
      "changes(since: 0) ended as \(String(describing: error)), and was to end as a refused answer that is too large"
    )
    return
  }
  #expect(bound == most)
  #expect(came > most)
  #expect(came < 2 * most, "the reading went on to \(came) bytes")
  let sent = try await server.sent()
  #expect(!sent.isWhole, "the connection stood until the whole body was sent")
}

/// Each byte comes well before the longest idle time has gone by, so that bound never ends this request.
@Test(.timeLimit(.minutes(1)))
func anAnswerThatTricklesInEndsWithTheWholeRequestsTime() async throws {
  let answer = Data(#"{"epoch":"e1","notes":[],"next":0,"more":false}"#.utf8)
  let server = try LocalServer(pieces: answer.map { Data([$0]) }, pause: .milliseconds(100))
  defer { await server.end() }
  let session = URLSession(
    configuration: URLSessionNotesAPI.configuration(longestIdle: 20, longestRequest: 1))
  let api = URLSessionNotesAPI(baseURL: try await server.start(), session: session)

  await #expect(throws: NotesAPIError.network) { try await api.changes(since: 0) }

  let sent = try await server.sent()
  #expect(!sent.isWhole)
  #expect(
    sent.bytes > 1, "nothing trickled in, so the test showed another bound than the request's")
}

/// The system takes a body in pieces of megabytes, and until one has gone out nothing that the session can see goes: a
/// line that takes each byte in time would be a hung one to it.
@Test(.timeLimit(.minutes(1)))
func aLargePutOnASlowLineIsNotTakenForAHungConnection() async throws {
  let server = try LocalServer(
    pieces: [Data(#"{"versions":{"e1":1}}"#.utf8)], taking: 1 << 20)
  defer { await server.end() }
  let session = URLSession(
    configuration: URLSessionNotesAPI.configuration(longestIdle: 1, longestRequest: 60))
  let api = URLSessionNotesAPI(baseURL: try await server.start(), session: session)

  let answer = try await api.putNote(
    id: testID(), base: .none, sameAsBase: false, content: .live(Data(count: 3 << 20)), epoch: "e1")

  #expect(try answer == .applied(saved(["e1": 1])))
}

@Test func theLargestPutAndItsAnswerHaveTheTimeTheyTakeOnTheSlowestLine() {
  let bytes = URLSessionNotesAPI.mostBytesOfABody + URLSessionNotesAPI.mostBytesOfAnAnswer
  let session = URLSessionNotesAPI.appSession.configuration
  #expect(
    session.timeoutIntervalForResource >= URLSessionNotesAPI.secondsOnTheSlowestLine(bytes))
  #expect(session.timeoutIntervalForRequest == 20)
}

/// As a caller's cancellation ends the chunks as the last one does, what came would pass for the whole.
@Test(.timeLimit(.minutes(1)))
func aCallCancelledWhileItsAnswerComesIsNoAnswer() async throws {
  let answer = Data(#"{"epoch":"e1","notes":[],"next":0,"more":false}"#.utf8)
  let server = try LocalServer(
    pieces: [answer] + Array(repeating: Data(" ".utf8), count: 300), pause: .milliseconds(100))
  defer { await server.end() }
  let session = URLSession(
    configuration: URLSessionNotesAPI.configuration(longestIdle: 20, longestRequest: 60))
  let api = URLSessionNotesAPI(baseURL: try await server.start(), session: session)
  let call = Task { try await api.changes(since: 0) }
  try await server.untilAPieceIsSent()
  // What the server sent is on its way until the session has it
  while await session.allTasks.map(\.countOfBytesReceived).max() ?? 0 < answer.count {
    await Task.yield()
  }
  call.cancel()
  await #expect(throws: NotesAPIError.cancelled) { try await call.value }
  let sent = try await server.sent()
  #expect(sent.bytes >= answer.count)
  #expect(!sent.isWhole)
}

@Test func aRefusedAnswerSaysInTheLogWhatWasFoundAndWhatIsWanted() {
  let tooLarge = NotesAPIError.refusedAnswer(.tooLarge(most: 10, came: 12))
  #expect(
    ("\(tooLarge)" as LogLine).text
      == "refusedAnswer(the body of an answer is to have at most 10 bytes, and 12 had come when its reading was stopped)"
  )
  let field = NotesAPIError.refusedAnswer(
    .field(
      "notes[0].id", found: "\(textOfTheServer: String(repeating: "x", count: 41))",
      wanted: "a note's id"))
  #expect(
    ("\(field)" as LogLine).text
      == "refusedAnswer(the field notes[0].id held \"\(String(repeating: "x", count: 40))\" and more, and is to hold a note's id)"
  )
}

/// The errors of the decoder and of an answer's check name neither, and may quote what they read.
@Test(
  .temporaryFolder,
  arguments: [
    (SyncColumn.base, "base", #"{"E1":1}"#), (.base, "base", #"{"e1":"tortoise"}"#),
    (.base, "base", "tortoise"), (.base, "base", ""),
    (.sent, "sent", #"{"a":1}"#), (.sent, "sent", "tortoise"), (.sent, "sent", "[1]"),
    (.sent, "sent", ""),
  ])
func aDamagedColumnIsAnErrorThatNamesItsNoteAndTheLengthOfWhatItHeld(
  column: SyncColumn, name: String, held: String
) async throws {
  let path = try tempStoreURL("damaged-column")
  let store = try await openStore(at: path)
  // Written out: one id in some two hundred made at random holds "235" or "ebeb", which are spellings of what is never shown
  let id = "7a10c4d8-3f69-4b02-9c1e-5d80f7a641c9"
  try await store.createNote(id: id, text: "typed", now: 1)
  try await withFile(path, file: .mustExist) { db in
    try await db.write { tx in
      try tx.execute("UPDATE notes SET \(identifier: name) = \(held)")
    }
  }
  let error = try #require(
    await #expect(throws: (any Error).self) { try await store.storedNote(id: id) })
  let line: LogLine = "\(error)"
  #expect(
    line.text.contains(
      "in the column \(name) of note \(id): it holds a text of \(held.utf8.count) bytes, "),
    "\(line)")
  #expect(NeverShown.shown(of: line) == [])
  #expect(error as? LocalStoreError == .damagedColumn(column, id: id, length: held.utf8.count))
}
