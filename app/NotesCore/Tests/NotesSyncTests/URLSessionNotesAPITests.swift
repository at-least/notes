import Foundation
import NotesAPI
import Testing

// The real HTTP client: JSON shapes per the server contract and the status
// mapping, over a stubbed URLProtocol. The stub answers through one static
// handler, so these tests run serialized.
@Suite(.serialized)
struct URLSessionNotesAPITests {
    init() {
        StubURLProtocol.handler = nil
        StubURLProtocol.failure = nil
    }

    // MARK: changes

    @Test func changesRequestsSinceAndLimitAtTheChangesPath() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url!.path == "/v1/changes")
            #expect(request.url?.query == "since=7&limit=500")
            return (200, Data(#"{"epoch":"e1","notes":[],"next":7,"more":false}"#.utf8))
        }
        _ = try await Self.stubbedAPI().changes(since: 7, limit: 500)
    }

    @Test func changesDecodesThePage() async throws {
        StubURLProtocol.handler = { _ in
            (200, Data("""
            {"epoch":"e1","notes":[{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","version":1,"seq":8,
             "deleted":false,"blob":null,"updated_at":99}],"next":8,"more":true}
            """.utf8))
        }
        let page = try await Self.stubbedAPI().changes(since: 0, limit: 1)
        let row = try #require(page.notes.first)
        #expect(page.epoch == "e1")
        #expect(row.updatedAt == 99 && row.blob == nil && !row.deleted)
        #expect(page.next == 8 && page.more)
    }

    @Test func aMalformedBodyIsABadResponse() async throws {
        StubURLProtocol.handler = { _ in (200, Data("not json".utf8)) }
        do {
            _ = try await Self.stubbedAPI().changes(since: 0, limit: 1)
            Issue.record("expected a bad response")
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
                _ = try await Self.stubbedAPI().changes(since: 0, limit: 1)
                Issue.record("expected an error for \(testCase.status)")
            } catch let error as NotesAPIError {
                #expect(error == testCase.expected)
            }
        }
    }

    // MARK: put note

    @Test func putNotePutsTheNoteIDInThePath() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url!.path == "/v1/notes/abc")
            return (200, Data(#"{"version":1,"seq":2}"#.utf8))
        }
        _ = try await Self.stubbedAPI().putNote(id: "abc", baseVersion: 0, deleted: false, blob: Data())
    }

    @Test func putNoteSendsAJSONPutRequest() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.httpMethod == "PUT")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            return (200, Data(#"{"version":1,"seq":2}"#.utf8))
        }
        _ = try await Self.stubbedAPI().putNote(id: "abc", baseVersion: 0, deleted: false, blob: Data())
    }

    @Test func putNoteEncodesADeletedNoteWithANullBlob() async throws {
        StubURLProtocol.handler = { request in
            let body = try! JSONSerialization.jsonObject(with: Self.bodyData(request)) as! [String: Any]
            #expect(body["base_version"] as! Int == 3)
            #expect(body["deleted"] as! Bool == true)
            #expect(body["blob"] is NSNull)
            return (200, Data(#"{"version":4,"seq":10}"#.utf8))
        }
        _ = try await Self.stubbedAPI().putNote(id: "abc", baseVersion: 3, deleted: true, blob: nil)
    }

    @Test func putNoteEncodesTheBlobAsBase64ForALivingNote() async throws {
        let blob = Data([1, 2, 3])
        StubURLProtocol.handler = { request in
            let body = try! JSONSerialization.jsonObject(with: Self.bodyData(request)) as! [String: Any]
            #expect(body["deleted"] as! Bool == false)
            #expect(body["blob"] as! String == blob.base64EncodedString())
            return (200, Data(#"{"version":1,"seq":2}"#.utf8))
        }
        _ = try await Self.stubbedAPI().putNote(id: "abc", baseVersion: 0, deleted: false, blob: blob)
    }

    @Test func putNoteReturnsTheNewVersionAndSeq() async throws {
        StubURLProtocol.handler = { _ in (200, Data(#"{"version":4,"seq":10}"#.utf8)) }
        let response = try await Self.stubbedAPI().putNote(id: "abc", baseVersion: 3, deleted: true, blob: nil)
        #expect(response.version == 4 && response.seq == 10)
    }

    @Test func putNote409CarriesTheCurrentRow() async throws {
        let rowJSON = """
        {"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","version":2,"seq":5,"deleted":false,
         "blob":"AAEC","updated_at":1234}
        """
        StubURLProtocol.handler = { _ in (409, Data(#"{"current":\#(rowJSON)}"#.utf8)) }
        do {
            _ = try await Self.stubbedAPI().putNote(id: "abc", baseVersion: 1, deleted: false, blob: Data())
            Issue.record("expected the conflict to carry the current row")
        } catch let NotesAPIError.conflict(current) {
            let row = try #require(current)
            #expect(row.updatedAt == 1234)
            #expect(row.blob == Data([0, 1, 2]))
        }
    }

    @Test func putNote409WithoutACurrentRowYieldsConflictWithoutANote() async throws {
        StubURLProtocol.handler = { _ in (409, Data(#"{"current":null}"#.utf8)) }
        do {
            _ = try await Self.stubbedAPI().putNote(id: "abc", baseVersion: 1, deleted: false, blob: Data())
            Issue.record("expected a conflict without a note")
        } catch let NotesAPIError.conflict(current) {
            #expect(current == nil)
        }
    }

    // MARK: keyring

    @Test func keyring404MeansNotSetUp() async throws {
        StubURLProtocol.handler = { _ in (404, Data()) }
        #expect(try await Self.stubbedAPI().getKeyring() == nil)
    }

    @Test func getKeyringReturnsTheKeyring() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url!.path == "/v1/keyring")
            return (200, Data(#"{"version":3,"blob":"AAEC"}"#.utf8))
        }
        let keyring = try await Self.stubbedAPI().getKeyring()
        #expect(keyring?.version == 3 && keyring?.blob == Data([0, 1, 2]))
    }

    @Test func putKeyringReturnsTheNewVersion() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url!.path == "/v1/keyring")
            let body = try! JSONSerialization.jsonObject(with: Self.bodyData(request)) as! [String: Any]
            #expect(body["base_version"] as! Int == 1)
            #expect(body["blob"] as! String == Data([9]).base64EncodedString())
            return (200, Data(#"{"version":7}"#.utf8))
        }
        let version = try await Self.stubbedAPI().putKeyring(baseVersion: 1, blob: Data([9]))
        #expect(version == 7)
    }

    @Test func putKeyring409CarriesTheCurrentKeyring() async throws {
        StubURLProtocol.handler = { _ in (409, Data(#"{"current":{"version":3,"blob":"AAEC"}}"#.utf8)) }
        do {
            _ = try await Self.stubbedAPI().putKeyring(baseVersion: 1, blob: Data([9]))
            Issue.record("expected the conflict to carry the current keyring")
        } catch let NotesAPIError.conflictKeyring(version, blob) {
            #expect(version == 3 && blob == Data([0, 1, 2]))
        }
    }

    @Test func putKeyring409WithoutACurrentKeyringIsABadResponse() async throws {
        StubURLProtocol.handler = { _ in (409, Data(#"{"current":null}"#.utf8)) }
        do {
            _ = try await Self.stubbedAPI().putKeyring(baseVersion: 1, blob: Data([9]))
            Issue.record("expected a bad response")
        } catch let error as NotesAPIError {
            #expect(error == .badResponse)
        }
    }

    // MARK: transport

    @Test func aTransportFailureIsANetworkError() async throws {
        // Port 1 on localhost: nothing listens, the request fails at the transport.
        let api = URLSessionNotesAPI(baseURL: URL(string: "http://127.0.0.1:1")!)
        do {
            _ = try await api.getKeyring()
            Issue.record("expected a network error")
        } catch let error as NotesAPIError {
            #expect(error == .network)
        }
    }

    @Test func aFailureThatIsNotATransportErrorIsABadResponse() async throws {
        StubURLProtocol.failure = NSError(domain: "test", code: 1)
        do {
            _ = try await Self.stubbedAPI().getKeyring()
            Issue.record("expected a bad response")
        } catch let error as NotesAPIError {
            #expect(error == .badResponse)
        }
    }

    private static func stubbedAPI() -> URLSessionNotesAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return URLSessionNotesAPI(baseURL: URL(string: "https://notes.example.com")!, session: session)
    }

    // URLProtocol hands the request body back as a stream, not as Data.
    private static func bodyData(_ request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            fatalError("no request body reached the stub")
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

final class StubURLProtocol: URLProtocol {
    /// (Int, Data?) the status and body to answer every request with, or an
    /// error to fail the request with. Set before the request; only one
    /// request runs per test.
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data?))?
    nonisolated(unsafe) static var failure: (any Error)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            fatalError("no request url reached the stub")
        }
        if let failure = Self.failure {
            client?.urlProtocol(self, didFailWithError: failure as NSError)
            return
        }
        guard let handler = Self.handler else {
            fatalError("no stub handler installed")
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(
            url: url, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
