import Foundation
import Testing

private let refusal =
  "this app is of an earlier form than the server: install the app that goes with it"

/// What an app that speaks /v1 sends, each request in the form its URLSessionNotesAPI gives it.
private let requestsOfTheEarlierApp: [(method: String, path: String, body: String?)] = [
  ("GET", "/v1/changes?since=0", nil),
  ("PUT", "/v1/notes/\(noteA)", #"{"base_version":1,"deleted":false,"blob":"eA=="}"#),
  ("PUT", "/v1/notes/\(noteA)", #"{"base_version":1,"deleted":true,"blob":null}"#),
  ("PUT", "/v1/notes/\(noteB)", #"{"base_version":0,"deleted":false,"blob":"eA=="}"#),
  ("GET", "/v1/keyring", nil),
  ("PUT", "/v1/keyring", #"{"base_version":1,"blob":"eA=="}"#),
]

@Test func theEarlierAppsRequestsAre410AndChangeNothing() async throws {
  try await withServer { s in
    _ = try await s.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
    _ = try await s.client.putKeyring(base: 0, blob: blobOf("wrapped"))
    let before = try await everyRow(of: s)
    #expect(before.count == 3, "a note, its revision and the keyring: \(before)")
    for (method, path, body) in requestsOfTheEarlierApp {
      let answer = try await s.client.send(method, path, body: body.map { Data($0.utf8) })
      #expect(answer.status == 410, "\(method) \(path): \(answer.status) \(answer.text)")
      #expect(answer.refusal == refusal, "\(method) \(path): \(answer.text)")
    }
    #expect(try await everyRow(of: s) == before)
  }
}

/// With no table left any request that asked the database would answer 500 and log a cause.
@Test func everyMethodUnderV1Is410WithoutAskingTheDatabase() async throws {
  try await withServer { s in
    try await breakTheStore(s)
    _ = s.loggedLines()
    for (method, path) in requestsOfTheEarlierApp.map({ ($0.method, $0.path) }) + [
      ("POST", "/v1/changes"), ("DELETE", "/v1/notes/\(noteA)"), ("GET", "/v1/nothing"),
      ("GET", "/v1/"),
    ] {
      let answer = try await s.client.send(method, path)
      #expect(answer.status == 410, "\(method) \(path): \(answer.status) \(answer.text)")
      let lines = s.loggedLines()
      let line = try #require(
        lines.count == 1 ? lines.first : nil, "\(method) \(path) logged \(lines)")
      #expect(line.hasPrefix("\(method) \(path.prefix { $0 != "?" }) 410 "), "logged \(line)")
      #expect(line.hasSuffix(": \(refusal)"), "logged \(line)")
    }
  }
}
