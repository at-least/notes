import Foundation
import NotesAPI
import NotesSyncTestSupport
import Testing

/// A UI test writes the rows of the app's fake server by hand.
@Test func aServersFileInWhichTwoRowsHoldOneSeqIsRefused() throws {
  func file(seqs: [Int]) throws -> Data {
    let rows = seqs.enumerated().map { index, seq in
      (
        "0000000\(index)-0000-4000-8000-000000000000",
        [
          "versions": ["e1": 1], "saveNumber": 1, "seq": seq, "deleted": true, "updatedAt": 1,
        ] as [String: Any]
      )
    }
    return try JSONSerialization.data(
      withJSONObject: ["notes": Dictionary(uniqueKeysWithValues: rows)])
  }
  #expect(try JSONDecoder().decode(ServerStandIn.self, from: file(seqs: [1, 2])).notes.count == 2)
  #expect(throws: DecodingError.self) {
    try JSONDecoder().decode(ServerStandIn.self, from: file(seqs: [2, 2]))
  }
}

/// `path` is from the repository's root. The gate's step app/core runs the tests that read such a file only where its `reads`
/// in one-gate.json name it.
private func fileOfTheRepository(_ path: String) throws -> Data {
  let root = (1...5).reduce(URL(fileURLWithPath: #filePath)) { folder, _ in
    folder.deletingLastPathComponent()
  }
  return try Data(contentsOf: root.appendingPathComponent(path))
}

/// The server is another package, which this one cannot import, so its number is read from the line that sets it.
@Test func theMostBytesOfABodyAreTheServersNumber() throws {
  let server = "server/Sources/NotesHTTP/Server.swift"
  let source = String(decoding: try fileOfTheRepository(server), as: UTF8.self)
  // Found outside the expectation, whose failure would else print the whole pattern as a program
  let found = source.firstMatch(of: /(?m)^public let maxBodyBytes = ([0-9]+) << ([0-9]+)$/)
  let line = try #require(
    found,
    "\(server) has no line `public let maxBodyBytes = <number> << <number>`: write the server's bound that way there, or change what this test looks for"
  )
  let (number, shift) = (try #require(Int(line.1)), try #require(Int(line.2)))
  #expect(
    URLSessionNotesAPI.mostBytesOfABody == number << shift,
    "mostBytesOfABody in app/NotesCore/Sources/NotesAPI/URLSessionNotesAPI.swift is not maxBodyBytes in \(server), which decides: write \(number) << \(shift) in URLSessionNotesAPI.swift"
  )
}

/// One case of note-put-cases.json, whose `about` says what each field is.
private struct PutCase: Decodable, CustomTestStringConvertible {
  struct Row: Decodable {
    let saveNumber: Int
    let versions: SavedVersions
    let isDeleted: Bool

    enum CodingKeys: String, CodingKey {
      case versions
      case saveNumber = "save_number"
      case isDeleted = "deleted"
    }
  }
  struct Put: Decodable {
    let base: SavedVersions
    let sameAsBase: Bool
    let blob: Data?
    let epoch: String

    enum CodingKeys: String, CodingKey {
      case base, blob, epoch
      case sameAsBase = "same_as_base"
    }
  }
  struct Answer: Decodable {
    let status: Int
    let versions: SavedVersions?
  }

  let name: String
  let epoch: String
  let row: Row?
  let put: Put
  let answer: Answer
  var testDescription: String { name }

  /// The list of cases that values can be made of, whole.
  static func all() throws -> [PutCase] {
    struct Table: Decodable { let cases: [PutCase] }
    let file = try fileOfTheRepository("note-put-cases.json")
    let cases = try JSONDecoder().decode(Table.self, from: file).cases
    try #require(!cases.isEmpty, "note-put-cases.json: cases is empty, so none would be run")
    return cases
  }
}

/// What the tests of both the package and the app ask in the server's place answers as the server does.
@Test(arguments: try PutCase.all())
private func thePutOfANoteAnswersAsTheServersTableOfCasesSays(_ test: PutCase) throws {
  let id = "aaaaaaaa-0000-4000-8000-000000000000"
  let starts = try #require(Int(test.epoch.dropFirst()), "\(test.epoch) is no epoch of a stand-in")
  var server = ServerStandIn(started: starts)
  try #require(server.epoch == test.epoch)
  if let row = test.row {
    server.place(
      id: id, versions: row.versions, saveNumber: row.saveNumber,
      blob: row.isDeleted ? nil : Data("standing".utf8), now: 1)
  }
  let before = server.notes[id]

  let content = test.put.blob.map(NoteContent.live) ?? .deleted
  let answer = Result {
    try server.putNote(
      id: id, base: test.put.base, sameAsBase: test.put.sameAsBase, content: content,
      epoch: test.put.epoch, now: 2)
  }

  let after = server.notes[id]
  switch (test.answer.status, answer) {
  case (200, .success(.applied(let versions))):
    #expect(versions == test.answer.versions)
    #expect(after?.versions == versions)
    #expect(after?.blob == test.put.blob)
    #expect(after?.seq == (before?.seq ?? 0) + 1)
  case (409, .success(.conflict(let current))):
    #expect(current.versions == test.row?.versions)
    #expect(current.content == (before?.blob.map(NoteContent.live) ?? .deleted))
    #expect(after == before, "a refused put wrote")
  case (412, .success(.otherEpoch)), (400, .failure(NotesAPIError.badRequest)):
    #expect(after == before, "a refused put wrote")
  default:
    Issue.record("the answer is \(answer), and the table's is \(test.answer.status)")
  }
}

/// The bounds are the server's: its rows and its bytes, of which a page has at least one row over.
@Test func aPageEndsAtARowsOrABytesBoundAndSaysThatMoreFollows() throws {
  var server = ServerStandIn()
  let ids = (1...3).map { "0000000\($0)-0000-4000-8000-000000000000" }
  // Ten bytes each: `{"e1":1}` and a blob of two
  for id in ids {
    server.place(id: id, versions: try saved(["e1": 1]), saveNumber: 1, blob: Data([1, 2]), now: 1)
  }
  func page(since: Int, rows: Int = 500, bytes: Int = 1 << 20) -> (ids: [String], more: Bool) {
    let page = server.changes(since: since, pageSize: rows, pageBytes: bytes)
    return (page.notes.map(\.id), page.hasMore)
  }
  #expect(page(since: 0) == (ids, false))
  #expect(page(since: 0, bytes: 29) == (Array(ids[..<2]), true))
  #expect(page(since: 0, bytes: 30) == (ids, false))
  #expect(page(since: 1, bytes: 1) == ([ids[1]], true), "a page with none of what is left")
  #expect(page(since: 2, bytes: 1) == ([ids[2]], false))
  #expect(page(since: 0, rows: 3) == (ids, true), "an end at the bound of rows says no more")
  #expect(page(since: 3, rows: 3) == ([], false))
}

/// The contract's bound is of a body, in which a blob is base64: `longest` is the longest blob that a body has room for
/// beside the 71 bytes of its other fields.
@Test func aBodyPastFourMebibytesIsTooLargeAndOneOfThatLengthIsTaken() throws {
  let id = "aaaaaaaa-0000-4000-8000-000000000000"
  let longest = Data(repeating: 0, count: 3 * ((1 << 20) - 18))
  var server = ServerStandIn()
  #expect(throws: NotesAPIError.tooLarge) {
    try server.putNote(
      id: id, base: .none, sameAsBase: false,
      content: .live(longest + Data(repeating: 0, count: 3)),
      epoch: "e1", now: 1)
  }
  #expect(server.notes.isEmpty, "a refused put wrote")
  #expect(
    try server.putNote(
      id: id, base: .none, sameAsBase: false, content: .live(longest), epoch: "e1", now: 1)
      == .applied(saved(["e1": 1])))
  #expect(throws: NotesAPIError.tooLarge) {
    try server.putKeyring(baseVersion: 0, blob: Data(repeating: 0, count: 3 << 20), epoch: "e1")
  }
  #expect(server.keyring == .absent)
}

@Test func anEmptyKeyringIsRefusedAndTheOneThatStandsStays() throws {
  var server = ServerStandIn()
  #expect(throws: NotesAPIError.badRequest) {
    try server.putKeyring(baseVersion: 0, blob: Data(), epoch: "e1")
  }
  #expect(server.keyring == .absent)
  try #require(try server.putKeyring(baseVersion: 0, blob: Data([1]), epoch: "e1") == .applied)
  #expect(throws: NotesAPIError.badRequest) {
    try server.putKeyring(baseVersion: 1, blob: Data(), epoch: "e1")
  }
  #expect(server.keyring == .present(KeyringResponse(version: 1, blob: Data([1]))))
}

@Test func anIDThatIsNoLowercaseUUIDIsRefusedAndNothingIsWritten() throws {
  var server = ServerStandIn()
  let id = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
  func put(_ id: String) throws -> PutNoteOutcome {
    try server.putNote(
      id: id, base: .none, sameAsBase: false, content: .live(Data([1])), epoch: "e1", now: 1)
  }
  for wrong in [
    "", id.uppercased(), String(id.dropLast()), id + "0", id.replacing("ec50-", with: "ec500"),
    String(id.dropLast()) + "g",
  ] {
    #expect(throws: NotesAPIError.badRequest, "\(wrong)") { try put(wrong) }
  }
  #expect(server.notes.isEmpty)
  #expect(try put(id) == .applied(saved(["e1": 1])))
}

/// As the server's `ofAKeyringsPutTheRequestsOwnFaultsComeFirstThenTheEpochThenWhatStands` has it.
@Test func aKeyringsPutIsRefusedForItselfThenForItsEpochThenForWhatStands() throws {
  var server = ServerStandIn(started: 2)
  func put(_ base: Int, on epoch: String, _ blob: Data = Data([2])) throws -> PutKeyringOutcome {
    try server.putKeyring(baseVersion: base, blob: blob, epoch: epoch)
  }
  #expect(try put(0, on: "e1") == .otherEpoch, "with none standing")
  #expect(
    try put(7, on: "e1") == .otherEpoch, "a base with none standing is a fault only in its epoch")
  #expect(throws: NotesAPIError.badRequest) { try put(7, on: "e2") }
  try #require(try put(0, on: "e2") == .applied)
  let standing = server.copy()

  for epoch in ["", "E2", String(repeating: "e", count: 33)] {
    #expect(throws: NotesAPIError.badRequest) { try put(1, on: epoch) }
  }
  #expect(throws: NotesAPIError.badRequest) { try put(1, on: "e1", Data()) }
  #expect(throws: NotesAPIError.badRequest) { try put(-1, on: "e1") }
  #expect(try put(1, on: "e1") == .otherEpoch)
  #expect(
    try put(0, on: "e1") == .otherEpoch, "the keyring that stands was looked at before the epoch")
  #expect(try put(0, on: "e2") == .conflict)
  #expect(server.copy() == standing, "a refused put wrote")
}
