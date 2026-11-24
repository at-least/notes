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
    }

    @Test func putNoteSendsNullBlobWhenDeleted() async throws {
        StubURLProtocol.handler = { request in
            let body = try! JSONSerialization.jsonObject(with: Self.bodyData(request)) as! [String: Any]
            #expect(body["base_version"] as! Int == 3)
            #expect(body["deleted"] as! Bool == true)
            #expect(body["blob"] is NSNull)
            #expect(request.url!.path == "/v1/notes/abc")
            return (200, Data(#"{"version":4,"seq":10}"#.utf8))
        }
        let response = try await Self.stubbedAPI().putNote(id: "abc", baseVersion: 3, deleted: true, blob: nil)
        #expect(response.version == 4 && response.seq == 10)
    }

    @Test func putNoteSendsBase64BlobWhenPresent() async throws {
        let blob = Data([1, 2, 3])
        StubURLProtocol.handler = { request in
            let body = try! JSONSerialization.jsonObject(with: Self.bodyData(request)) as! [String: Any]
            #expect(body["deleted"] as! Bool == false)
            #expect(body["blob"] as! String == blob.base64EncodedString())
            return (200, Data(#"{"version":1,"seq":2}"#.utf8))
        }
        _ = try await Self.stubbedAPI().putNote(id: "abc", baseVersion: 0, deleted: false, blob: blob)
    }

    @Test func putNote409CarriesTheCurrentRow() async throws {
        let rowJSON = """
        {"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","version":2,"seq":5,"deleted":false,
         "blob":"AAEC","updated_at":1234}
        """
        StubURLProtocol.handler = { _ in (409, Data(#"{"current":\#(rowJSON)}"#.utf8)) }
        do {
            _ = try await Self.stubbedAPI().putNote(id: "abc", baseVersion: 1, deleted: false, blob: Data())
            Issue.record("expected conflict")
        } catch let NotesAPIError.conflict(current) {
            let row = try #require(current)
            #expect(row.updatedAt == 1234)
            #expect(row.blob == Data([0, 1, 2]))
        }
    }

    @Test func putNote409WithoutCurrent() async throws {
        StubURLProtocol.handler = { _ in (409, Data(#"{"current":null}"#.utf8)) }
        do {
            _ = try await Self.stubbedAPI().putNote(id: "abc", baseVersion: 1, deleted: false, blob: Data())
            Issue.record("expected conflict")
        } catch let NotesAPIError.conflict(current) {
            #expect(current == nil)
        }
    }

    @Test func statusMapping() async throws {
        let cases: [(status: Int, expected: NotesAPIError)] = [
            (400, .badRequest), (413, .tooLarge), (500, .serverError(500)),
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

    @Test func changesDecodesUpdatedAt() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url?.query == "since=7&limit=500")
            return (200, Data("""
            {"epoch":"e1","notes":[{"id":"0b79ec50-1111-4fbd-8654-4566a6b1a111","version":1,"seq":8,
             "deleted":false,"blob":null,"updated_at":99}],"next":8,"more":false}
            """.utf8))
        }
        let page = try await Self.stubbedAPI().changes(since: 7, limit: 500)
        #expect(page.epoch == "e1")
        #expect(page.notes.first?.updatedAt == 99)
        #expect(page.next == 8)
        #expect(!page.more)
    }

    @Test func keyring404MeansNotSetUp() async throws {
        StubURLProtocol.handler = { _ in (404, Data()) }
        #expect(try await Self.stubbedAPI().getKeyring() == nil)
    }

    @Test func keyringPutConflictCarriesCurrent() async throws {
        StubURLProtocol.handler = { request in
            let body = try! JSONSerialization.jsonObject(with: Self.bodyData(request)) as! [String: Any]
            #expect(body["base_version"] as! Int == 1)
            return (409, Data(#"{"current":{"version":3,"blob":"AAEC"}}"#.utf8))
        }
        do {
            _ = try await Self.stubbedAPI().putKeyring(baseVersion: 1, blob: Data([9]))
            Issue.record("expected conflict")
        } catch let NotesAPIError.conflictKeyring(version, blob) {
            #expect(version == 3 && blob == Data([0, 1, 2]))
        }
    }

    @Test func transportFailureIsNetwork() async throws {
        // Port 1 on localhost: nothing listens, the request fails at the transport.
        let api = URLSessionNotesAPI(baseURL: URL(string: "http://127.0.0.1:1")!)
        do {
            _ = try await api.getKeyring()
            Issue.record("expected a network error")
        } catch let error as NotesAPIError {
            #expect(error == .network)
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
    /// (Int, Data?) the status and body to answer every request with. Set
    /// before the request; only one request runs per test.
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data?))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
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
