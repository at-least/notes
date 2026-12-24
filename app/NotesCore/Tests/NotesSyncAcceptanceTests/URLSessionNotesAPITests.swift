import Foundation
import NotesAPI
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
    #expect(outcome == .applied(saved(["e1": 4])))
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
      outcome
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
  @Test(arguments: ["", #""epoch":"","#, #""epoch":"E1","#, #""epoch":null,"#])
  func aKeyringsAnswerWithNoEpochOfTheFormIsABadResponse(field: String) async throws {
    stub.answer = (200, Data("{\(field)\"keyring\":null}".utf8))
    await #expect(throws: NotesAPIError.badResponse) { try await stub.api().keyring() }
  }

  /// Compared with the run's alone, it would be taken for another start of the server.
  @Test(arguments: ["", #""epoch":"","#, #""epoch":"E1","#])
  func aPageWithNoEpochOfTheFormIsABadResponse(field: String) async throws {
    stub.answer = (200, Data("{\(field)\"notes\":[],\"next\":0,\"more\":false}".utf8))
    await #expect(throws: NotesAPIError.badResponse) {
      _ = try await stub.api().changes(since: 0)
    }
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
      for base in [SavedVersions.none, saved(["e1": 3, "9f": 5])] {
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

  @Test func connectionLostTransportCodesAreNetworkErrors() async throws {
    let codes: [URLError.Code] = [
      .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
      .notConnectedToInternet, .networkConnectionLost, .secureConnectionFailed,
      .serverCertificateUntrusted,
    ]
    for code in codes {
      stub.failure = URLError(code)
      do {
        let keyring = try await stub.api().keyring()
        Issue.record("expected a network error for \(code), got \(keyring)")
      } catch let error as NotesAPIError {
        #expect(error == .network)
      }
    }
  }

  @Test func aTransportCodeOutsideTheConnectionLostSetIsABadResponse() async throws {
    stub.failure = URLError(.badServerResponse)
    do {
      let keyring = try await stub.api().keyring()
      Issue.record("expected a bad response, got \(keyring)")
    } catch let error as NotesAPIError {
      #expect(error == .badResponse)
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

  /// The answers for a request, which is then among those its test finds.
  static func answers(to request: URLRequest) -> Answers? {
    guard let host = request.url?.host() else { return nil }
    let sent = request.readingItsBodyStream()
    return byHost.withLock {
      $0[host]?.requests.append(sent)
      return $0[host]
    }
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
    guard let url = request.url, let answers = Stub.answers(to: request) else {
      return fail(DidNot("no stub has the host of \(request)"))
    }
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
