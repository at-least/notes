import Foundation
import ServerTestSupport
import Testing

/// One case of note-put-cases.json, whose `about` says what each field is.
private struct Case: CustomTestStringConvertible {
  struct Row: Decodable {
    var version: Int64
    var versions: Versions
    var deleted: Bool
  }
  struct Answer: Decodable {
    var status: Int
    var versions: Versions?
  }

  var name: String
  var testDescription: String { name }
  var epoch: String
  var row: Row?
  var put: Data
  var answer: Answer

  /// Every case of the file at the repository's root. `put` is kept as the file has it, as a body that is to be refused
  /// decodes as nothing.
  static func all() throws -> [Case] {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let file = try Data(contentsOf: root.appendingPathComponent("note-put-cases.json"))
    let table = try #require(try JSONSerialization.jsonObject(with: file) as? [String: Any])
    let cases = try #require(table["cases"] as? [[String: Any]])
    try #require(!cases.isEmpty, "note-put-cases.json holds no case, so none would be run")
    return try cases.map { fields in
      let name = try #require(fields["name"] as? String, "a case with no name: \(fields)")
      func json(_ key: String) throws -> Data {
        try JSONSerialization.data(
          withJSONObject: try #require(fields[key], "\(name): no \(key)"),
          options: .fragmentsAllowed)
      }
      return Case(
        name: name, epoch: try #require(fields["epoch"] as? String, "\(name): no epoch"),
        row: try JSONDecoder().decode(Row?.self, from: json("row")), put: try json("put"),
        answer: try JSONDecoder().decode(Answer.self, from: json("answer")))
    }
  }
}

/// What a put of a note answers, whole: the app's stand-ins for the server are held to the same file.
@Test(arguments: try Case.all())
private func aPutOfANoteAnswersAsTheTableOfCasesSays(_ test: Case) async throws {
  try await withTemporaryFolder { folder in
    try await withServer(
      database: folder.appendingPathComponent("notes.db").path, epoch: test.epoch
    ) { s in
      let standing = blobOf("standing")
      if let row = test.row {
        try await placeNote(
          s, id: noteA, version: row.version, versions: row.versions, deleted: row.deleted,
          blob: row.deleted ? nil : standing)
      }
      let before = try await everyRow(of: s)
      let answer = try await s.client.send("PUT", "/v2/notes/\(noteA)", body: test.put)
      #expect(answer.status == test.answer.status, "\(test.name): \(answer.text)")
      let page = try #require(try await s.client.changes(since: 0).decoded(ChangesAnswer.self))
      switch test.answer.status {
      case 200:
        let versions = try #require(test.answer.versions, "\(test.name): a 200 with no versions")
        #expect(try answer.versions() == versions, "\(test.name)")
        #expect(page.notes.map(\.versions) == [versions], "\(test.name): the row that stands")
        let sent = try #require(
          try JSONSerialization.jsonObject(with: test.put) as? [String: Any])
        #expect(page.notes.first?.deleted == sent["deleted"] as? Bool, "\(test.name)")
        #expect(
          page.notes.first?.blob?.base64EncodedString() == sent["blob"] as? String, "\(test.name)"
        )
      case 409:
        let current = answer.decoded(ConflictAnswer.self)?.current
        #expect(current?.versions == test.row?.versions, "\(test.name): \(answer.text)")
        #expect(current?.deleted == test.row?.deleted, "\(test.name): \(answer.text)")
        #expect(page.notes == [current], "\(test.name): current is not the row that stands")
        #expect(try await everyRow(of: s) == before, "\(test.name): a refused put wrote")
      case 400:
        #expect(answer.refusal != nil, "\(test.name): \(answer.text)")
        #expect(try await everyRow(of: s) == before, "\(test.name): a refused put wrote")
      default:
        Issue.record("\(test.name): the answer \(test.answer.status) is none of 200, 409 and 400")
      }
    }
  }
}
