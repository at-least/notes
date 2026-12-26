import Foundation
import NotesLog
import Testing

@testable import Notes_iOS

@Suite
struct ServerAddressTests {
  @Test
  func theAddressIsHTTPSAtTheHostOfThePlist() throws {
    #expect(
      try ServerAddress.url(host: "notes.example.com").absoluteString == "https://notes.example.com"
    )
  }

  @Test(arguments: [
    nil, "", " ", "https:", "https://notes.example.com", "notes.example.com/v1",
    "$(NOTES_SERVER_HOST)",
  ])
  func aPlistWithNoHostIsRefusedInWordsThatNameTheSetting(host: String?) {
    let refusal = #expect(throws: ServerAddress.NoHost.self) { try ServerAddress.url(host: host) }
    let line = refusal?.lineInTheLog.description
    #expect(line?.contains("NOTES_SERVER_HOST") == true)
    if let host, !host.isEmpty, host != "$(NOTES_SERVER_HOST)" {
      #expect(line?.contains(" is a text of \(host.utf8.count) bytes, ") == true)
    }
  }

  /// A Debug build, which every test runs in, never names the real server.
  @Test
  func theAppTheseTestsRunInNamesTheExampleHost() {
    #expect(
      Bundle.main.object(forInfoDictionaryKey: ServerAddress.infoKey.description) as? String
        == "notes.example.com")
  }
}
