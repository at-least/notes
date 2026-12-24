import Foundation
import NotesStore
import ServerTestSupport
import Testing

/// One case of note-put-cases.json, whose `about` says what each field is.
private struct Case: CustomTestStringConvertible {
  struct Row: Decodable {
    var saveNumber: Int64
    var versions: Versions
    var deleted: Bool

    private enum CodingKeys: String, CodingKey {
      case versions, deleted
      case saveNumber = "save_number"
    }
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

  /// Every case of `lists` of the file at the repository's root. `put` is kept as the file has it, as a body that is to
  /// be refused decodes as nothing.
  static func all(of lists: [String]) throws -> [Case] {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let file = try Data(contentsOf: root.appendingPathComponent("note-put-cases.json"))
    let table = try #require(try JSONSerialization.jsonObject(with: file) as? [String: Any])
    let cases = try lists.flatMap { list in
      let cases = try #require(table[list] as? [[String: Any]], "note-put-cases.json: no \(list)")
      try #require(!cases.isEmpty, "note-put-cases.json: \(list) is empty, so none would be run")
      return cases
    }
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

/// What a stand-in for the server takes: a put whose every field is of its type, its epoch and its base of their form, and its
/// content a living note's blob or that it is deleted.
private struct Values: Decodable {
  var epoch: String
  var base: Versions
  var sameAsBase: Bool
  var deleted: Bool
  var blob: Data?

  private enum CodingKeys: String, CodingKey {
    case epoch, base, deleted, blob
    case sameAsBase = "same_as_base"
  }

  private static func isEpoch(_ text: String) -> Bool {
    text.range(of: #"^[a-z0-9]{1,32}\z"#, options: .regularExpression) != nil
  }

  /// Whether `put` is made of such values.
  static func canMake(_ put: Data) -> Bool {
    // Decoded, a blob that is missing is one that is null, and a field beside the five is left out
    guard let fields = try? JSONSerialization.jsonObject(with: put) as? [String: Any],
      Set(fields.keys) == ["epoch", "base", "same_as_base", "deleted", "blob"],
      let values = try? JSONDecoder().decode(Values.self, from: put)
    else { return false }
    return values.deleted == (values.blob == nil) && isEpoch(values.epoch)
      && values.base.allSatisfy { epoch, number in number >= 1 && isEpoch(epoch) }
  }
}

extension ServerAcceptance {
  /// A stand-in runs `cases` whole, so none of them may be a body it cannot be given; and one it can be given, put among
  /// the `bodies`, it would never run.
  @Test func theTablesCasesAreMadeOfValuesAndItsBodiesAreNot() throws {
    for test in try Case.all(of: ["cases"]) {
      #expect(Values.canMake(test.put), "\(test.name): it belongs to bodies")
    }
    for test in try Case.all(of: ["bodies"]) {
      #expect(!Values.canMake(test.put), "\(test.name): it belongs to cases")
    }
  }

  /// Both lists, whole, as this server reads JSON. A stand-in for it in the app's tests takes values, and runs `cases`
  /// whole.
  @Test(arguments: try Case.all(of: ["cases", "bodies"]))
  private func aPutOfANoteAnswersAsTheTableOfCasesSays(_ test: Case) async throws {
    try await withTemporaryFolder { folder in
      try await withServer(
        newDatabase: folder.appendingPathComponent("notes.db").path, epoch: Epoch(test.epoch)
      ) { s in
        let standing = blobOf("standing")
        if let row = test.row {
          try await placeNote(
            s, id: noteA, saveNumber: row.saveNumber, versions: row.versions, deleted: row.deleted,
            blob: row.deleted ? nil : standing)
        }
        let before = try await everyRow(of: s)
        let answer = try await s.client.send("PUT", "/v1/notes/\(noteA)", body: test.put)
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
        case 400, 412:
          #expect(answer.refusal != nil, "\(test.name): \(answer.text)")
          #expect(try await everyRow(of: s) == before, "\(test.name): a refused put wrote")
        default:
          Issue.record(
            "\(test.name): the answer \(test.answer.status) is none of 200, 409, 400 and 412")
        }
      }
    }
  }
}
