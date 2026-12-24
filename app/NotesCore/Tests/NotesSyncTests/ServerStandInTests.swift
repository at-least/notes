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

    enum CodingKeys: String, CodingKey {
      case base, blob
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
    let root = (1...5).reduce(URL(fileURLWithPath: #filePath)) { folder, _ in
      folder.deletingLastPathComponent()
    }
    let file = try Data(contentsOf: root.appendingPathComponent("note-put-cases.json"))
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
  let answer = Result { () throws(NotesAPIError) in
    try server.putNote(
      id: id, base: test.put.base, sameAsBase: test.put.sameAsBase, content: content, now: 2)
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
  case (400, .failure(.badRequest)):
    #expect(after == before, "a refused put wrote")
  default:
    Issue.record("the answer is \(answer), and the table's is \(test.answer.status)")
  }
}
