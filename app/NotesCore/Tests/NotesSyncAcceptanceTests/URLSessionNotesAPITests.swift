import Foundation
import NotesAPI
import Testing

// The stub answers through one static handler, so these tests run serialized.
@Suite(.serialized)
struct URLSessionNotesAPITests {
    init() {
        StubURLProtocol.handler = nil
        StubURLProtocol.failure = nil
        StubURLProtocol.rawResponse = nil
        StubURLProtocol.rawBody = nil
    }

    @Test func changesRequestsSinceAtTheChangesPath() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url?.path == "/v1/changes")
            #expect(request.url?.query == "since=7")
            return (200, Data(#"{"epoch":"e1","notes":[],"next":7,"more":false}"#.utf8))
        }
        _ = try await Self.makeStubbedAPI().changes(since: 7)
    }

    @Test func changesDecodesThePage() async throws {
        StubURLProtocol.handler = { _ in
            (
                200,
                Data(
                    """
                    {"epoch":"e1","notes":[{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","version":1,
                     "deleted":false,"blob":"AAEC","updated_at":99}],"next":8,"more":true}
                    """.utf8)
            )
        }
        let page = try await Self.makeStubbedAPI().changes(since: 0)
        let row = try #require(page.notes.first)
        #expect(page.epoch == "e1")
        #expect(row.updatedAt == 99)
        #expect(row.content == .live(Data([0, 1, 2])))
        #expect(page.next == 8)
        #expect(page.more)
    }

    @Test func changesDecodesAPaddedBase64BlobBackToItsBytes() async throws {
        StubURLProtocol.handler = { _ in
            (
                200,
                Data(
                    """
                    {"epoch":"e1","notes":[{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","version":1,
                     "deleted":false,"blob":"CQ==","updated_at":5}],"next":6,"more":false}
                    """.utf8)
            )
        }
        let page = try await Self.makeStubbedAPI().changes(since: 0)
        #expect(try #require(page.notes.first).content == .live(Data([9])))
    }

    @Test func aRowWhoseDeletedFlagAndBlobDisagreeIsABadResponse() async throws {
        let rows = [
            #"{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","version":1,"deleted":true,"blob":"AAEC","updated_at":1}"#,
            #"{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","version":1,"deleted":false,"blob":null,"updated_at":1}"#,
        ]
        for row in rows {
            StubURLProtocol.handler = { _ in
                (200, Data(#"{"epoch":"e1","notes":[\#(row)],"next":0,"more":false}"#.utf8))
            }
            do {
                let page = try await Self.makeStubbedAPI().changes(since: 0)
                Issue.record("expected a bad response for \(row), got \(page)")
            } catch let error as NotesAPIError {
                #expect(error == .badResponse)
            }
        }
    }

    @Test func aRowWithoutABlobKeyIsABadResponse() async throws {
        StubURLProtocol.handler = { _ in
            (
                200,
                Data(
                    """
                    {"epoch":"e1","notes":[{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","version":1,
                     "deleted":true,"updated_at":1}],"next":0,"more":false}
                    """.utf8)
            )
        }
        do {
            let page = try await Self.makeStubbedAPI().changes(since: 0)
            Issue.record("expected a bad response, got \(page)")
        } catch let error as NotesAPIError {
            #expect(error == .badResponse)
        }
    }

    @Test func aNullNotesArrayIsABadResponse() async throws {
        StubURLProtocol.handler = { _ in
            (200, Data(#"{"epoch":"e1","notes":null,"next":0,"more":false}"#.utf8))
        }
        do {
            let page = try await Self.makeStubbedAPI().changes(since: 0)
            Issue.record("expected a bad response, got \(page)")
        } catch let error as NotesAPIError {
            #expect(error == .badResponse)
        }
    }

    @Test func aMalformedBodyIsABadResponse() async throws {
        StubURLProtocol.handler = { _ in (200, Data("not json".utf8)) }
        do {
            let page = try await Self.makeStubbedAPI().changes(since: 0)
            Issue.record("expected a bad response, got \(page)")
        } catch let error as NotesAPIError {
            #expect(error == .badResponse)
        }
    }

    @Test func a2xxOtherThan200IsABadResponse() async throws {
        StubURLProtocol.handler = { _ in
            (201, Data(#"{"epoch":"e1","notes":[],"next":7,"more":false}"#.utf8))
        }
        do {
            let page = try await Self.makeStubbedAPI().changes(since: 7)
            Issue.record("expected a bad response, got \(page)")
        } catch let error as NotesAPIError {
            #expect(error == .badResponse)
        }
    }

    @Test func errorStatusesMapToTheirErrors() async throws {
        let cases: [(status: Int, expected: NotesAPIError)] = [
            (400, .badRequest), (413, .tooLarge), (404, .badResponse),
            (500, .serverError(500)), (599, .serverError(599)),
        ]
        for testCase in cases {
            StubURLProtocol.handler = { _ in (testCase.status, nil) }
            do {
                let page = try await Self.makeStubbedAPI().changes(since: 0)
                Issue.record("expected an error for \(testCase.status), got \(page)")
            } catch let error as NotesAPIError {
                #expect(error == testCase.expected)
            }
        }
    }

    @Test func aFailingCallSendsExactlyOneRequest() async throws {
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func bump() {
                lock.lock()
                count += 1
                lock.unlock()
            }
        }
        let counter = Counter()
        StubURLProtocol.handler = { _ in
            counter.bump()
            return (500, Data())
        }
        do {
            let page = try await Self.makeStubbedAPI().changes(since: 0)
            Issue.record("expected a server error, got \(page)")
        } catch let error as NotesAPIError {
            #expect(error == .serverError(500))
        }
        #expect(counter.count == 1)
    }

    @Test func putNotePutsTheNoteIDInThePath() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url?.path == "/v1/notes/abc")
            return (200, Data(#"{"version":1}"#.utf8))
        }
        _ = try await Self.makeStubbedAPI().putNote(id: "abc", baseVersion: 0, content: .live(Data()))
    }

    @Test func theNoteIDGoesOutLowercased() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url?.path == "/v1/notes/0b79ec50-1111-4fbd-8654-4566a6b1a111")
            return (200, Data(#"{"version":1}"#.utf8))
        }
        _ = try await Self.makeStubbedAPI().putNote(
            id: "0B79EC50-1111-4FBD-8654-4566A6B1A111", baseVersion: 0, content: .live(Data()))
    }

    @Test func putNoteSendsAJSONPutRequest() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.httpMethod == "PUT")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            return (200, Data(#"{"version":1}"#.utf8))
        }
        _ = try await Self.makeStubbedAPI().putNote(id: "abc", baseVersion: 0, content: .live(Data()))
    }

    @Test func putNoteEncodesADeletedNoteWithANullBlob() async throws {
        StubURLProtocol.handler = { request in
            let body = (try? JSONSerialization.jsonObject(with: Self.bodyData(request))) as? [String: Any]
            #expect(body?["base_version"] as? Int == 3)
            #expect(body?["deleted"] as? Bool == true)
            #expect(body?["blob"] is NSNull)
            return (200, Data(#"{"version":4}"#.utf8))
        }
        _ = try await Self.makeStubbedAPI().putNote(id: "abc", baseVersion: 3, content: .deleted)
    }

    @Test func putNoteEncodesTheBlobAsBase64ForALivingNote() async throws {
        let blob = Data([1, 2, 3])
        StubURLProtocol.handler = { request in
            let body = (try? JSONSerialization.jsonObject(with: Self.bodyData(request))) as? [String: Any]
            #expect(body?["deleted"] as? Bool == false)
            #expect(body?["blob"] as? String == blob.base64EncodedString())
            return (200, Data(#"{"version":1}"#.utf8))
        }
        _ = try await Self.makeStubbedAPI().putNote(id: "abc", baseVersion: 0, content: .live(blob))
    }

    @Test func putNoteReturnsTheAppliedVersion() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"version":4}"#.utf8)) }
        let outcome = try await Self.makeStubbedAPI().putNote(id: "abc", baseVersion: 3, content: .deleted)
        #expect(outcome == .applied(version: 4))
    }

    @Test func putNoteConflictIsAnOutcomeCarryingTheCurrentRow() async throws {
        let rowJSON = """
            {"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","version":2,"deleted":false,
             "blob":"AAEC","updated_at":1234}
            """
        StubURLProtocol.handler = { _ in (409, Data(#"{"current":\#(rowJSON)}"#.utf8)) }
        let outcome = try await Self.makeStubbedAPI().putNote(id: "abc", baseVersion: 1, content: .live(Data()))
        #expect(
            outcome
                == .conflict(
                    current: NoteRow(
                        id: "0b79ec50-1111-4fbd-8654-4566a6b1a111", version: 2,
                        content: .live(Data([0, 1, 2])), updatedAt: 1234)))
    }

    @Test func putNoteConflictWithoutACurrentRowCarriesNil() async throws {
        StubURLProtocol.handler = { _ in (409, Data(#"{"current":null}"#.utf8)) }
        let outcome = try await Self.makeStubbedAPI().putNote(id: "abc", baseVersion: 1, content: .live(Data()))
        #expect(outcome == .conflict(current: nil))
    }

    @Test func aPutNoteStatusOutsideItsAnswersIsItsError() async throws {
        let cases: [(status: Int, expected: NotesAPIError)] = [
            (201, .badResponse), (400, .badRequest), (413, .tooLarge), (500, .serverError(500)),
        ]
        for testCase in cases {
            StubURLProtocol.handler = { _ in (testCase.status, Data(#"{"version":1}"#.utf8)) }
            await #expect(throws: testCase.expected, "status \(testCase.status)") {
                try await Self.makeStubbedAPI().putNote(id: "abc", baseVersion: 0, content: .live(Data()))
            }
        }
    }

    @Test func aKeyringStatusOutsideItsAnswersIsItsError() async throws {
        let cases: [(status: Int, expected: NotesAPIError)] = [
            (201, .badResponse), (400, .badRequest), (413, .tooLarge), (500, .serverError(500)),
        ]
        for testCase in cases {
            StubURLProtocol.handler = { _ in (testCase.status, Data(#"{"version":3,"blob":"AAEC"}"#.utf8)) }
            await #expect(throws: testCase.expected, "GET, status \(testCase.status)") {
                try await Self.makeStubbedAPI().getKeyring()
            }
            await #expect(throws: testCase.expected, "PUT, status \(testCase.status)") {
                try await Self.makeStubbedAPI().putKeyring(baseVersion: 1, blob: Data([9]))
            }
        }
    }

    @Test func putKeyringSendsAJSONPutRequest() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.httpMethod == "PUT")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            return (200, Data(#"{"version":2}"#.utf8))
        }
        _ = try await Self.makeStubbedAPI().putKeyring(baseVersion: 1, blob: Data([9]))
    }

    @Test func keyring404MeansNotSetUp() async throws {
        StubURLProtocol.handler = { _ in (404, Data()) }
        #expect(try await Self.makeStubbedAPI().getKeyring() == .absent)
    }

    @Test func getKeyringReturnsTheKeyring() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url?.path == "/v1/keyring")
            return (200, Data(#"{"version":3,"blob":"AAEC"}"#.utf8))
        }
        #expect(
            try await Self.makeStubbedAPI().getKeyring()
                == .present(KeyringResponse(version: 3, blob: Data([0, 1, 2]))))
    }

    @Test func putKeyringSendsTheBaseAndTheBlob() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url?.path == "/v1/keyring")
            let body = (try? JSONSerialization.jsonObject(with: Self.bodyData(request))) as? [String: Any]
            #expect(body?["base_version"] as? Int == 1)
            #expect(body?["blob"] as? String == Data([9]).base64EncodedString())
            return (200, Data("{}".utf8))
        }
        _ = try await Self.makeStubbedAPI().putKeyring(baseVersion: 1, blob: Data([9]))
    }

    /// A server built before the answer became `{}` still sends `{"version"}`: the client reads the status alone.
    @Test(arguments: ["{}", #"{"version":7}"#])
    func putKeyringIsAppliedOn200AndConflictOn409WhateverTheBody(body: String) async throws {
        StubURLProtocol.handler = { _ in (200, Data(body.utf8)) }
        #expect(try await Self.makeStubbedAPI().putKeyring(baseVersion: 1, blob: Data([9])) == .applied)
        StubURLProtocol.handler = { _ in (409, Data(body.utf8)) }
        #expect(try await Self.makeStubbedAPI().putKeyring(baseVersion: 1, blob: Data([9])) == .conflict)
    }

    @Test func connectionLostTransportCodesAreNetworkErrors() async throws {
        let codes: [URLError.Code] = [
            .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
            .notConnectedToInternet, .networkConnectionLost, .secureConnectionFailed,
            .serverCertificateUntrusted,
        ]
        for code in codes {
            StubURLProtocol.failure = URLError(code)
            do {
                let keyring = try await Self.makeStubbedAPI().getKeyring()
                Issue.record("expected a network error for \(code), got \(keyring)")
            } catch let error as NotesAPIError {
                #expect(error == .network)
            }
        }
    }

    @Test func aTransportCodeOutsideTheConnectionLostSetIsABadResponse() async throws {
        StubURLProtocol.failure = URLError(.badServerResponse)
        do {
            let keyring = try await Self.makeStubbedAPI().getKeyring()
            Issue.record("expected a bad response, got \(keyring)")
        } catch let error as NotesAPIError {
            #expect(error == .badResponse)
        }
    }

    @Test func aCancelledRequestIsNoBadResponse() async throws {
        StubURLProtocol.failure = URLError(.cancelled)
        do {
            let keyring = try await Self.makeStubbedAPI().getKeyring()
            Issue.record("expected a cancelled request, got \(keyring)")
        } catch let error as NotesAPIError {
            #expect(error == .cancelled)
        }
    }

    @Test func aNonHTTPResponseIsABadResponseWhateverItsBody() async throws {
        StubURLProtocol.rawResponse = URLResponse(
            url: try #require(URL(string: "https://notes.example.com/v1/keyring")),
            mimeType: nil, expectedContentLength: 0, textEncodingName: nil
        )
        StubURLProtocol.rawBody = Data(#"{"version":3,"blob":"AAEC"}"#.utf8)
        do {
            let keyring = try await Self.makeStubbedAPI().getKeyring()
            Issue.record("expected a bad response, got \(keyring)")
        } catch let error as NotesAPIError {
            #expect(error == .badResponse)
        }
    }

    @Test func aTransportFailureIsANetworkError() async throws {
        let api = URLSessionNotesAPI(baseURL: try #require(URL(string: "http://127.0.0.1:1")))
        do {
            let keyring = try await api.getKeyring()
            Issue.record("expected a network error, got \(keyring)")
        } catch let error as NotesAPIError {
            #expect(error == .network)
        }
    }

    @Test func aFailureThatIsNotATransportErrorIsABadResponse() async throws {
        StubURLProtocol.failure = NSError(domain: "test", code: 1)
        do {
            let keyring = try await Self.makeStubbedAPI().getKeyring()
            Issue.record("expected a bad response, got \(keyring)")
        } catch let error as NotesAPIError {
            #expect(error == .badResponse)
        }
    }

    private static func makeStubbedAPI() throws -> URLSessionNotesAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return URLSessionNotesAPI(baseURL: try #require(URL(string: "https://notes.example.com")), session: session)
    }

    // URLProtocol hands the request body back as a stream, not as Data.
    private static func bodyData(_ request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            Issue.record("no request body reached the stub")
            return Data()
        }
        stream.open()
        defer { stream.close() }
        var body = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            body.append(buffer, count: read)
        }
        return body
    }
}

final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data?))?
    nonisolated(unsafe) static var failure: (any Error)?
    nonisolated(unsafe) static var rawResponse: URLResponse?
    nonisolated(unsafe) static var rawBody: Data?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            Issue.record("no request url reached the stub")
            client?.urlProtocol(self, didFailWithError: NSError(domain: "StubURLProtocol", code: 1))
            return
        }
        if let failure = Self.failure {
            client?.urlProtocol(self, didFailWithError: failure as NSError)
            return
        }
        if let raw = Self.rawResponse {
            client?.urlProtocol(self, didReceive: raw, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.rawBody ?? Data())
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        guard let handler = Self.handler else {
            Issue.record("no stub handler installed")
            client?.urlProtocol(self, didFailWithError: NSError(domain: "StubURLProtocol", code: 1))
            return
        }
        let (status, body) = handler(request)
        let response = HTTPURLResponse(
            url: url, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        )
        guard let response else {
            Issue.record("the stub could not build its HTTP response")
            client?.urlProtocol(self, didFailWithError: NSError(domain: "StubURLProtocol", code: 1))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
