import Foundation
import NotesAPI
import NotesLog
import NotesSyncTestSupport
import Synchronization
import Testing

struct URLSessionNotesAPITests {
  private let stub = Stub()

  @Test func changesRequestsSinceAtTheChangesPath() async throws {
    stub.answer = (200, Data(#"{"epoch":"e1","notes":[],"next":7,"more":false}"#.utf8))
    _ = try await stub.api().changes(since: 7)
    let request = try stub.onlyRequest()
    #expect(request.url?.path == "/v1/changes")
    #expect(request.url?.query == "since=7")
  }

  @Test func changesDecodesThePage() async throws {
    stub.answer = (
      200,
      Data(
        """
        {"epoch":"e1","notes":[{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","versions":{"e1":1},
         "deleted":false,"blob":"AAEC","updated_at":99}],"next":8,"more":true}
        """.utf8)
    )
    let page = try await stub.api().changes(since: 0)
    let row = try #require(page.notes.first)
    #expect(page.epoch == "e1")
    #expect(row.updatedAt == 99)
    #expect(row.content == .live(Data([0, 1, 2])))
    #expect(page.next == 8)
    #expect(page.hasMore)
  }

  @Test func changesDecodesAPaddedBase64BlobBackToItsBytes() async throws {
    stub.answer = (
      200,
      Data(
        """
        {"epoch":"e1","notes":[{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","versions":{"e1":1},
         "deleted":false,"blob":"CQ==","updated_at":5}],"next":6,"more":false}
        """.utf8)
    )
    let page = try await stub.api().changes(since: 0)
    #expect(try #require(page.notes.first).content == .live(Data([9])))
  }

  @Test func aRowWhoseDeletedFlagAndBlobDisagreeIsABadResponse() async throws {
    let rows = [
      #"{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","versions":{"e1":1},"deleted":true,"blob":"AAEC","updated_at":1}"#,
      #"{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","versions":{"e1":1},"deleted":false,"blob":null,"updated_at":1}"#,
    ]
    for row in rows {
      stub.answer = (200, Data(#"{"epoch":"e1","notes":[\#(row)],"next":0,"more":false}"#.utf8))
      do {
        let page = try await stub.api().changes(since: 0)
        Issue.record("expected a bad response for \(row), got \(page)")
      } catch let error as NotesAPIError {
        #expect(error == .badResponse)
      }
    }
  }

  @Test func aRowWithoutABlobKeyIsABadResponse() async throws {
    stub.answer = (
      200,
      Data(
        """
        {"epoch":"e1","notes":[{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","versions":{"e1":1},
         "deleted":true,"updated_at":1}],"next":0,"more":false}
        """.utf8)
    )
    do {
      let page = try await stub.api().changes(since: 0)
      Issue.record("expected a bad response, got \(page)")
    } catch let error as NotesAPIError {
      #expect(error == .badResponse)
    }
  }

  @Test func aNullNotesArrayIsABadResponse() async throws {
    stub.answer = (200, Data(#"{"epoch":"e1","notes":null,"next":0,"more":false}"#.utf8))
    do {
      let page = try await stub.api().changes(since: 0)
      Issue.record("expected a bad response, got \(page)")
    } catch let error as NotesAPIError {
      #expect(error == .badResponse)
    }
  }

  @Test func aMalformedBodyIsABadResponse() async throws {
    stub.answer = (200, Data("not json".utf8))
    do {
      let page = try await stub.api().changes(since: 0)
      Issue.record("expected a bad response, got \(page)")
    } catch let error as NotesAPIError {
      #expect(error == .badResponse)
    }
  }

  @Test func a2xxOtherThan200IsABadResponse() async throws {
    stub.answer = (201, Data(#"{"epoch":"e1","notes":[],"next":7,"more":false}"#.utf8))
    do {
      let page = try await stub.api().changes(since: 7)
      Issue.record("expected a bad response, got \(page)")
    } catch let error as NotesAPIError {
      #expect(error == .badResponse)
    }
  }

  @Test func errorStatusesMapToTheirErrors() async throws {
    let cases: [(status: Int, expected: NotesAPIError)] = [
      (400, .badRequest), (413, .tooLarge), (404, .otherForm),
      (500, .serverError(500)), (599, .serverError(599)),
    ]
    for testCase in cases {
      stub.answer = (testCase.status, nil)
      do {
        let page = try await stub.api().changes(since: 0)
        Issue.record("expected an error for \(testCase.status), got \(page)")
      } catch let error as NotesAPIError {
        #expect(error == testCase.expected)
      }
    }
  }

  @Test func aFailingCallSendsExactlyOneRequest() async throws {
    stub.answer = (500, Data())
    do {
      let page = try await stub.api().changes(since: 0)
      Issue.record("expected a server error, got \(page)")
    } catch let error as NotesAPIError {
      #expect(error == .serverError(500))
    }
    #expect(stub.requests.count == 1)
  }

  @Test func putNotePutsTheNoteIDInThePath() async throws {
    stub.answer = (200, Data(#"{"versions":{"e1":1}}"#.utf8))
    _ = try await stub.api().putNote(
      id: "abc", base: .none, sameAsBase: false, content: .live(Data()), epoch: "e1")
    #expect(try stub.onlyRequest().url?.path == "/v1/notes/abc")
  }

  @Test func putNoteSendsTheIDAsMade() async throws {
    stub.answer = (200, Data(#"{"versions":{"e1":1}}"#.utf8))
    _ = try await stub.api().putNote(
      id: "0B79EC50-1111-4FBD-8654-4566A6B1A111", base: .none, sameAsBase: false,
      content: .live(Data()), epoch: "e1")
    #expect(
      try stub.onlyRequest().url?.path == "/v1/notes/0B79EC50-1111-4FBD-8654-4566A6B1A111",
      "the id goes out as made, so the wire matches the blob's authenticated data")
  }

  @Test func putNoteSendsAJSONPutRequest() async throws {
    stub.answer = (200, Data(#"{"versions":{"e1":1}}"#.utf8))
    _ = try await stub.api().putNote(
      id: "abc", base: .none, sameAsBase: false, content: .live(Data()), epoch: "e1")
    let request = try stub.onlyRequest()
    #expect(request.httpMethod == "PUT")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
  }

  @Test func putNoteEncodesADeletedNoteWithANullBlob() async throws {
    stub.answer = (200, Data(#"{"versions":{"e1":4}}"#.utf8))
    _ = try await stub.api().putNote(
      id: "abc", base: saved(["e1": 3]), sameAsBase: false, content: .deleted, epoch: "e1")
    let body = try stub.onlyRequest().jsonBody()
    #expect(body["base"] as? [String: Int] == ["e1": 3])
    #expect(body["same_as_base"] as? Bool == false)
    #expect(body["deleted"] as? Bool == true)
    #expect(body["blob"] is NSNull)
  }

  @Test func putNoteSaysThatTheContentIsTheVersionOfItsBase() async throws {
    stub.answer = (200, Data(#"{"versions":{"e1":3,"e2":5}}"#.utf8))
    _ = try await stub.api().putNote(
      id: "abc", base: saved(["e1": 3, "e2": 5]), sameAsBase: true, content: .live(Data([1])),
      epoch: "e1")
    let body = try stub.onlyRequest().jsonBody()
    #expect(body["base"] as? [String: Int] == ["e1": 3, "e2": 5])
    #expect(body["same_as_base"] as? Bool == true)
  }

  @Test func bothPutsNameTheEpochOfTheReadTheyRestOn() async throws {
    stub.answer = (200, Data(#"{"versions":{"e1":4}}"#.utf8))
    _ = try await stub.api().putNote(
      id: "abc", base: saved(["e1": 3]), sameAsBase: false, content: .deleted, epoch: "9f")
    _ = try await stub.api().putKeyring(baseVersion: 1, blob: Data([9]), epoch: "9f")
    #expect(try stub.requests.map { try $0.jsonBody()["epoch"] as? String } == ["9f", "9f"])
  }

  @Test func aPutThatNamedAnotherStartsEpochIsAnOutcomeOfItsOwn() async throws {
    stub.answer = (412, Data(#"{"error":"another start's"}"#.utf8))
    #expect(try await putAnything() == .otherEpoch)
    #expect(
      try await stub.api().putKeyring(baseVersion: 1, blob: Data([9]), epoch: "e1") == .otherEpoch)
  }

  @Test func putNoteEncodesTheBlobAsBase64ForALivingNote() async throws {
    let blob = Data([1, 2, 3])
    stub.answer = (200, Data(#"{"versions":{"e1":1}}"#.utf8))
    _ = try await stub.api().putNote(
      id: "abc", base: .none, sameAsBase: false, content: .live(blob), epoch: "e1")
    let body = try stub.onlyRequest().jsonBody()
    #expect(body["deleted"] as? Bool == false)
    #expect(body["blob"] as? String == blob.base64EncodedString())
  }

  @Test func putNoteReturnsTheVersionsTheNoteStandsOn() async throws {
    stub.answer = (200, Data(#"{"versions":{"e1":4}}"#.utf8))
    let outcome = try await stub.api().putNote(
      id: "abc", base: saved(["e1": 3]), sameAsBase: false, content: .deleted, epoch: "e1")
    #expect(try outcome == .applied(saved(["e1": 4])))
  }

  @Test func putNoteConflictIsAnOutcomeCarryingTheCurrentRow() async throws {
    let rowJSON = """
      {"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","versions":{"e1":2},"deleted":false,
       "blob":"AAEC","updated_at":1234}
      """
    stub.answer = (409, Data(#"{"current":\#(rowJSON)}"#.utf8))
    let outcome = try await stub.api().putNote(
      id: "abc", base: saved(["e1": 1]), sameAsBase: false, content: .live(Data()), epoch: "e1")
    #expect(
      try outcome
        == .conflict(
          current: NoteRow(
            id: "0b79ec50-1111-4fbd-8654-4566a6b1a111", versions: saved(["e1": 2]),
            content: .live(Data([0, 1, 2])), updatedAt: 1234)))
  }

  /// The contract always gives a row: without one the answer names nothing the note could stand on.
  @Test(arguments: [#"{"current":null}"#, "{}"])
  func aPutNoteConflictWithoutACurrentRowIsABadResponse(body: String) async throws {
    stub.answer = (409, Data(body.utf8))
    await #expect(throws: NotesAPIError.badResponse) {
      try await stub.api().putNote(
        id: "abc", base: saved(["e1": 1]), sameAsBase: false, content: .live(Data()), epoch: "e1")
    }
  }

  /// A saved note always has a number. Taken as its versions, `{}` would have the note stand as one never uploaded.
  @Test func versionsWithNoNumberAreABadResponse() async throws {
    let row =
      #"{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","versions":{},"deleted":false,"blob":"AAEC","updated_at":1}"#
    stub.answer = (200, Data(#"{"versions":{}}"#.utf8))
    await #expect(throws: NotesAPIError.badResponse, "a 200") { try await putAnything() }
    stub.answer = (409, Data(#"{"current":\#(row)}"#.utf8))
    await #expect(throws: NotesAPIError.badResponse, "a 409's row") { try await putAnything() }
    stub.answer = (200, Data(#"{"epoch":"e1","notes":[\#(row)],"next":1,"more":false}"#.utf8))
    await #expect(throws: NotesAPIError.badResponse, "a page's row") {
      _ = try await stub.api().changes(since: 0)
    }
  }

  @discardableResult
  private func putAnything() async throws -> PutNoteOutcome {
    try await stub.api().putNote(
      id: "abc", base: saved(["e1": 1]), sameAsBase: false, content: .live(Data([1])), epoch: "e1")
  }

  @Test func aPutNoteStatusOutsideItsAnswersIsItsError() async throws {
    let cases: [(status: Int, expected: NotesAPIError)] = [
      (201, .badResponse), (400, .badRequest), (404, .otherForm), (413, .tooLarge),
      (500, .serverError(500)),
    ]
    for testCase in cases {
      stub.answer = (testCase.status, Data(#"{"versions":{"e1":1}}"#.utf8))
      await #expect(throws: testCase.expected, "status \(testCase.status)") {
        try await stub.api().putNote(
          id: "abc", base: .none, sameAsBase: false, content: .live(Data()), epoch: "e1")
      }
    }
  }

  @Test func aKeyringStatusOutsideItsAnswersIsItsError() async throws {
    let cases: [(status: Int, expected: NotesAPIError)] = [
      (201, .badResponse), (400, .badRequest), (404, .otherForm), (413, .tooLarge),
      (500, .serverError(500)),
    ]
    for testCase in cases {
      stub.answer = (
        testCase.status, Data(#"{"epoch":"e1","keyring":{"version":3,"blob":"AAEC"}}"#.utf8)
      )
      await #expect(throws: testCase.expected, "GET, status \(testCase.status)") {
        try await stub.api().keyring()
      }
      await #expect(throws: testCase.expected, "PUT, status \(testCase.status)") {
        try await stub.api().putKeyring(baseVersion: 1, blob: Data([9]), epoch: "e1")
      }
    }
  }

  @Test func putKeyringSendsAJSONPutRequest() async throws {
    stub.answer = (200, Data("{}".utf8))
    _ = try await stub.api().putKeyring(baseVersion: 1, blob: Data([9]), epoch: "e1")
    let request = try stub.onlyRequest()
    #expect(request.httpMethod == "PUT")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
  }

  @Test func aNullKeyringMeansNotSetUp() async throws {
    stub.answer = (200, Data(#"{"epoch":"e2","keyring":null}"#.utf8))
    #expect(try await stub.api().keyring() == KeyringRead(epoch: "e2", keyring: .absent))
  }

  /// Read as "no keyring", either would have this device set a password up over the account's.
  @Test(arguments: [#"{"epoch":"e1"}"#, #"{"epoch":"e1","version":3,"blob":"AAEC"}"#])
  func aKeyringsAnswerWithoutItsFieldIsABadResponse(body: String) async throws {
    stub.answer = (200, Data(body.utf8))
    await #expect(throws: NotesAPIError.badResponse) { try await stub.api().keyring() }
  }

  /// Every put with it would be a 400, and the sentence of a 400 names a note, which is not at fault.
  @Test(arguments: ["", #""epoch":null,"#])
  func aKeyringsAnswerWithNoEpochIsABadResponse(field: String) async throws {
    stub.answer = (200, Data("{\(field)\"keyring\":null}".utf8))
    await #expect(throws: NotesAPIError.badResponse) { try await stub.api().keyring() }
  }

  /// A page's, compared with the run's alone, would be taken for another start of the server.
  @Test(arguments: ["", "E1", String(repeating: "e", count: 33), "e 1", "e1\n"])
  func anEpochOfAnotherFormIsRefusedByItsField(epoch: String) async throws {
    let written = epoch.replacing("\n", with: #"\n"#)
    let refusal = NotesAPIError.refusedAnswer(
      .field(
        "epoch", found: "\(textOfTheServer: epoch)",
        wanted: "an epoch, 1 to 32 characters of a-z and 0-9"))
    stub.answer = (200, Data(#"{"epoch":"\#(written)","keyring":null}"#.utf8))
    await #expect(throws: refusal) { try await stub.api().keyring() }
    stub.answer = (200, Data(#"{"epoch":"\#(written)","notes":[],"next":0,"more":false}"#.utf8))
    await #expect(throws: refusal) { try await stub.api().changes(since: 0) }
  }

  @Test func aPageWithoutAnEpochIsABadResponse() async throws {
    stub.answer = (200, Data(#"{"notes":[],"next":0,"more":false}"#.utf8))
    await #expect(throws: NotesAPIError.badResponse) { try await stub.api().changes(since: 0) }
  }

  @Test(arguments: [
    "", "0B79EC50-1111-4FBD-8654-4566A6B1A111", "0b79ec50-1111-4fbd-8654-4566a6b1a11",
    "0b79ec5001111-4fbd-8654-4566a6b1a111", "0b79ec50-1111-4fbd-8654-4566a6b1a11g",
  ])
  func aRowWhoseIDIsNoLowercaseUUIDIsRefusedByItsPlace(id: String) async throws {
    func refusal(_ field: LogLine) -> NotesAPIError {
      .refusedAnswer(
        .field(
          field, found: "\(textOfTheServer: id)", wanted: "a note's id, a lowercase UUID"))
    }
    let (right, wrong) = (row(), row(id: id))
    stub.answer = (200, page(of: right, wrong))
    await #expect(throws: refusal("notes[1].id")) { try await stub.api().changes(since: 0) }
    stub.answer = (409, Data(#"{"current":\#(wrong)}"#.utf8))
    await #expect(throws: refusal("current.id")) { try await putAnything() }
  }

  @Test func versionsOfAnotherFormAreRefusedByTheNameOrTheNumberAtFault() async throws {
    let epoch: LogLine = "an epoch, 1 to 32 characters of a-z and 0-9"
    let number: LogLine = "a whole number from 1"
    let cases: [(versions: String, field: LogLine, found: LogLine, wanted: LogLine)] = [
      (#"{"e1":1,"E2":3}"#, "versions, a name in it,", #""E2""#, epoch),
      (#"{"":3}"#, "versions, a name in it,", #""""#, epoch),
      (#"{"e1":1,"e2":0}"#, #"versions."e2""#, "0", number),
      (#"{"e2":-7}"#, #"versions."e2""#, "-7", number),
      (#"{"e2":"3"}"#, #"versions."e2""#, "no whole number", number),
      (#"{"e2":9223372036854775808}"#, #"versions."e2""#, "no whole number", number),
    ]
    for (versions, field, found, wanted) in cases {
      func refusal(_ place: LogLine) -> NotesAPIError {
        .refusedAnswer(.field("\(place)\(field)", found: found, wanted: wanted))
      }
      stub.answer = (200, page(of: row(versions: versions)))
      await #expect(throws: refusal("notes[0]."), "\(versions)") {
        try await stub.api().changes(since: 0)
      }
      stub.answer = (200, Data(#"{"versions":\#(versions)}"#.utf8))
      await #expect(throws: refusal(""), "\(versions)") { try await putAnything() }
    }
  }

  /// A name of these two marks in turn, 1 MiB of it, took the decoder up to 21 s (measured
  /// 2026-12-25 on the mini, a debug build of Swift 6.4.3), as it hashes each name in one Unicode
  /// form, which takes the square of the length. Written as it came or as escapes, it is refused at once.
  @Test(.timeLimit(.minutes(1)), arguments: ["\u{301}\u{316}", #"\u0301\u0316"#])
  func aNameOfAMebibyteOfAccentsIsRefusedBeforeAnythingHashesIt(marks: String) async throws {
    let name = String(repeating: marks, count: (1 << 20) / 4)
    let shown = marks == #"\u0301\u0316"# ? marks : "<CC><81><CC><96>"
    let held = String(repeating: shown, count: 10)
    let refusal = NotesAPIError.refusedAnswer(
      .field(
        "notes[0].versions, a name in it,", found: "\(textOfTheServer: held)",
        wanted: "an epoch, 1 to 32 characters of a-z and 0-9"))
    stub.answer = (200, page(of: row(versions: #"{"\#(name)":1}"#)))
    await #expect(throws: refusal) { try await stub.api().changes(since: 0) }
  }

  /// The largest row there is came in the largest put the server takes, on a base of no version, which leaves its blob the
  /// most room. A blob of zeros has no slash in its base64, which this app would write as two bytes.
  @Test func theLargestRightAnswerIsTaken() async throws {
    let start = String(repeating: "e", count: 32)
    let most = URLSessionNotesAPI.mostBytesOfABody
    let around = #"{"base":{},"blob":"","deleted":false,"epoch":"\#(start)","same_as_base":false}"#
    let blob = Data(count: (most - around.utf8.count) / 4 * 3)
    stub.answer = (200, Data(#"{"versions":{"\#(start)":1}}"#.utf8))
    _ = try await stub.api().putNote(
      id: "abc", base: .none, sameAsBase: false, content: .live(blob), epoch: start)
    let put = try stub.onlyRequest().sentBody().count
    #expect((most - 3...most).contains(put), "the put has \(put) bytes, and is to be the largest")

    let largest = Int.max
    let row =
      #"{"blob":"\#(blob.base64EncodedString())","deleted":false,"id":"\#(rowID)","updated_at":\#(largest),"versions":{"\#(start)":\#(largest)}}"#
    let page = Data(
      (#"{"epoch":"\#(start)","more":false,"next":\#(largest),"notes":[\#(row)]}"# + "\n").utf8)
    #expect(
      page.count > most, "the answer is no larger than the put, and shows nothing of the bound")
    stub.answer = (200, page)
    let read = try await stub.api().changes(since: 0)
    #expect(read.notes.map(\.content) == [.live(blob)])
    stub.answer = (409, Data((#"{"current":\#(row)}"# + "\n").utf8))
    #expect(try await putAnything() == .conflict(current: try #require(read.notes.first)))
  }

  private let rowID = "0b79ec50-1111-4fbd-8654-4566a6b1a111"

  private func row(id: String? = nil, versions: String = #"{"e1":1}"#) -> String {
    #"{"id":"\#(id ?? rowID)","versions":\#(versions),"deleted":false,"blob":"AAEC","updated_at":1}"#
  }

  private func page(of rows: String...) -> Data {
    Data(#"{"epoch":"e1","notes":[\#(rows.joined(separator: ","))],"next":9,"more":false}"#.utf8)
  }

  @Test func keyringReturnsTheKeyringAndTheEpochOfTheStartThatAnswered() async throws {
    stub.answer = (200, Data(#"{"epoch":"e2","keyring":{"version":3,"blob":"AAEC"}}"#.utf8))
    #expect(
      try await stub.api().keyring()
        == KeyringRead(
          epoch: "e2", keyring: .present(KeyringResponse(version: 3, blob: Data([0, 1, 2])))))
    #expect(try stub.onlyRequest().url?.path == "/v1/keyring")
  }

  @Test func putKeyringSendsTheBaseAndTheBlob() async throws {
    stub.answer = (200, Data("{}".utf8))
    _ = try await stub.api().putKeyring(baseVersion: 1, blob: Data([9]), epoch: "e1")
    let request = try stub.onlyRequest()
    #expect(request.url?.path == "/v1/keyring")
    let body = try request.jsonBody()
    #expect(body["base_version"] as? Int == 1)
    #expect(body["blob"] as? String == Data([9]).base64EncodedString())
  }

  /// The server refuses a body with any other byte, and one that writes a character as a `\u` escape. The blob is one
  /// whose base64 is slashes, which the encoder writes as `\/`.
  @Test func everyBodyIsASCIIWithoutAUnicodeEscape() async throws {
    let blob = Data(repeating: 0xFF, count: 6)
    stub.answer = (200, Data(#"{"versions":{"e1":1}}"#.utf8))
    for content in [NoteContent.live(blob), .deleted] {
      for base in [SavedVersions.none, try saved(["e1": 3, "9f": 5])] {
        _ = try await stub.api().putNote(
          id: "abc", base: base, sameAsBase: false, content: content, epoch: "e1")
      }
    }
    _ = try await stub.api().putKeyring(baseVersion: 1, blob: blob, epoch: "e1")
    #expect(stub.requests.count == 5)
    for request in stub.requests {
      let body = try request.sentBody()
      let text = String(decoding: body, as: UTF8.self)
      #expect(!body.isEmpty)
      #expect(body.allSatisfy { (0x01...0x7F).contains($0) }, "\(text)")
      #expect(!text.contains(#"\u"#))
    }
  }

  @Test func putKeyringIsAppliedOn200AndConflictOn409() async throws {
    stub.answer = (200, Data("{}".utf8))
    #expect(
      try await stub.api().putKeyring(baseVersion: 1, blob: Data([9]), epoch: "e1") == .applied)
    stub.answer = (409, Data("{}".utf8))
    #expect(
      try await stub.api().putKeyring(baseVersion: 1, blob: Data([9]), epoch: "e1") == .conflict)
  }

  /// A sync that ends on one of these says nothing: the device is offline, or the connection broke, while it was being
  /// secured too.
  @Test(arguments: [
    URLError.Code.timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
    .notConnectedToInternet, .networkConnectionLost, .secureConnectionFailed,
    .dataNotAllowed, .internationalRoamingOff, .callIsActive,
  ])
  func aCodeOfADeviceOfflineOrOfABrokenConnectionIsANetworkError(code: URLError.Code) async throws {
    stub.failure = URLError(code)
    await #expect(throws: NotesAPIError.network) { try await stub.api().keyring() }
  }

  @Test(arguments: [
    URLError.Code.serverCertificateHasBadDate, .serverCertificateUntrusted,
    .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
  ])
  func aCodeOfACertificateNotToTrustSaysSo(code: URLError.Code) async throws {
    stub.failure = URLError(code)
    await #expect(throws: NotesAPIError.untrustedServer(code: code.rawValue)) {
      try await stub.api().keyring()
    }
  }

  /// From -1206 to -995 are those of a request, a connection and a certificate.
  @Test func noOtherCodeIsSilentOrOfTheServersCertificate() async throws {
    let named = [
      -1001, -1003, -1004, -1005, -1006, -1009, -1018, -1019, -1020, -1200, -1201, -1202, -1203,
      -1204, URLError.Code.cancelled.rawValue,
    ]
    for code in (-1210)...(-990) where !named.contains(code) {
      stub.failure = URLError(URLError.Code(rawValue: code))
      await #expect(throws: NotesAPIError.badResponse, "the code \(code)") {
        try await stub.api().keyring()
      }
    }
  }

  @Test func aCancelledRequestIsNoBadResponse() async throws {
    stub.failure = URLError(.cancelled)
    do {
      let keyring = try await stub.api().keyring()
      Issue.record("expected a cancelled request, got \(keyring)")
    } catch let error as NotesAPIError {
      #expect(error == .cancelled)
    }
  }

  @Test func aNonHTTPResponseIsABadResponseWhateverItsBody() async throws {
    stub.rawResponse = URLResponse(
      url: try #require(URL(string: "https://notes.invalid/v1/keyring")),
      mimeType: nil, expectedContentLength: 0, textEncodingName: nil
    )
    stub.rawBody = Data(#"{"version":3,"blob":"AAEC"}"#.utf8)
    do {
      let keyring = try await stub.api().keyring()
      Issue.record("expected a bad response, got \(keyring)")
    } catch let error as NotesAPIError {
      #expect(error == .badResponse)
    }
  }

  @Test func aTransportFailureIsANetworkError() async throws {
    let api = URLSessionNotesAPI(baseURL: try #require(URL(string: "http://127.0.0.1:1")))
    do {
      let keyring = try await api.keyring()
      Issue.record("expected a network error, got \(keyring)")
    } catch let error as NotesAPIError {
      #expect(error == .network)
    }
  }

  @Test func aFailureThatIsNotATransportErrorIsABadResponse() async throws {
    stub.failure = NSError(domain: "test", code: 1)
    do {
      let keyring = try await stub.api().keyring()
      Issue.record("expected a bad response, got \(keyring)")
    } catch let error as NotesAPIError {
      #expect(error == .badResponse)
    }
  }
}

extension URLRequest {
  /// URLProtocol hands the request body back as a stream, not as Data.
  fileprivate func readingItsBodyStream() -> URLRequest {
    guard let stream = httpBodyStream else { return self }
    stream.open()
    defer { stream.close() }
    var body = Data()
    let bufferSize = 4096
    var buffer = [UInt8](repeating: 0, count: bufferSize)
    while stream.hasBytesAvailable {
      // The buffer outlives the read, which fills at most its size
      let read: Int = buffer.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { return 0 }
        return unsafe stream.read(
          unsafe base.assumingMemoryBound(to: UInt8.self), maxLength: bufferSize)
      }
      if read <= 0 { break }
      body.append(contentsOf: buffer.prefix(read))
    }
    var request = self
    request.httpBody = body
    return request
  }

  fileprivate func sentBody() throws -> Data {
    try #require(httpBody, "no request body reached the stub")
  }

  fileprivate func jsonBody() throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: sentBody()) as? [String: Any])
  }
}

/// One test's answers and the requests that got them, kept under a host of its own: URLSession builds the URLProtocol
/// itself, so a request finds its test's answers by the host it was sent to. An answer is a value, and what was sent is
/// expected on in the test: a failure on URLProtocol's thread would belong to no test.
struct Stub {
  struct Answers {
    var requests: [URLRequest] = []
    var answer: (status: Int, body: Data?)?
    var failure: (any Error & Sendable)?
    var rawResponse: URLResponse?
    var rawBody: Data?
  }

  private static let byHost = Mutex<[String: Answers]>([:])

  let host = UUID().uuidString.lowercased() + ".stub"

  static func answers(forHost host: String) -> Answers? {
    byHost.withLock { $0[host] }
  }

  /// Has `request` be among those that the test of `host` finds. A host that no test has given an answer keeps none.
  static func record(_ request: URLRequest, sentTo host: String) {
    let sent = request.readingItsBodyStream()
    byHost.withLock { $0[host]?.requests.append(sent) }
  }

  var requests: [URLRequest] { Self.answers(forHost: host)?.requests ?? [] }

  func onlyRequest() throws -> URLRequest {
    let sent = requests
    try #require(sent.count == 1)
    return sent[0]
  }

  private func set(_ change: (inout Answers) -> Void) {
    Self.byHost.withLock { change(&$0[host, default: Answers()]) }
  }

  var answer: (status: Int, body: Data?)? {
    get { Self.answers(forHost: host)?.answer }
    nonmutating set { set { $0.answer = newValue } }
  }
  var failure: (any Error & Sendable)? {
    get { Self.answers(forHost: host)?.failure }
    nonmutating set { set { $0.failure = newValue } }
  }
  var rawResponse: URLResponse? {
    get { Self.answers(forHost: host)?.rawResponse }
    nonmutating set { set { $0.rawResponse = newValue } }
  }
  var rawBody: Data? {
    get { Self.answers(forHost: host)?.rawBody }
    nonmutating set { set { $0.rawBody = newValue } }
  }

  func api() throws -> URLSessionNotesAPI {
    guard let given = Self.answers(forHost: host),
      given.answer != nil || given.failure != nil || given.rawResponse != nil
    else { throw DidNot("the test gave its stub no answer") }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    let session = URLSession(configuration: configuration)
    return URLSessionNotesAPI(
      baseURL: try #require(URL(string: "https://\(host)")), session: session)
  }
}

final class StubURLProtocol: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    // `Stub.api()` gives no client before its test gave an answer
    guard let url = request.url, let host = url.host(), let answers = Stub.answers(forHost: host)
    else { return fail(DidNot("no stub has the host of \(request)")) }
    Stub.record(request, sentTo: host)
    if let failure = answers.failure { return fail(failure) }
    if let raw = answers.rawResponse { return finish(raw, answers.rawBody) }
    guard let (status, body) = answers.answer,
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"])
    else { return fail(DidNot("the stub has no HTTP answer to \(request)")) }
    finish(response, body)
  }

  private func fail(_ error: any Error) {
    client?.urlProtocol(self, didFailWithError: error as NSError)
  }

  private func finish(_ response: URLResponse, _ body: Data?) {
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: body ?? Data())
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
