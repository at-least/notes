import Foundation
import ProcessRunner
import Testing

/// `app/server-host.sh` with the variables that Xcode gives a build phase. The script runs no program, so nothing here
/// builds an app.
@Suite struct ServerHostTests {
  private static let script = URL(filePath: #filePath).deletingLastPathComponent().appending(
    path: "../../../app/server-host.sh"
  ).standardizedFileURL.path

  /// What it ends with and says where the build is given `host`, or no such setting at all.
  private func build(givenHost host: String?) throws -> (end: End, text: String) {
    var environment = ["CONFIGURATION": "Release"]
    environment["NOTES_SERVER_HOST"] = host
    return try attempt(
      [Self.script], environment: environment, without: host == nil ? ["NOTES_SERVER_HOST"] : [])
  }

  @Test(arguments: [nil, ""])
  func aBuildThatIsGivenNoHostEndsWithTheLineToWrite(host: String?) throws {
    let (end, said) = try build(givenHost: host)
    #expect(end == .exited(1), "\(said)")
    #expect(
      said.hasPrefix(
        "error: the build setting NOTES_SERVER_HOST is empty, so this Release build has no server to ask: "
          + "have the line \"NOTES_SERVER_HOST = <the host alone, with no https://>\" in "),
      "\(said)")
  }

  @Test(arguments: [
    "https://notes.example.com", "notes.example.com/", "notes.example.com:443", "notes example",
    "$(HOST)", "notes.example.com\n",
  ])
  func aBuildThatIsGivenMoreThanAHostEndsWithWhatItWasGivenAndTheLineToWrite(host: String) throws {
    let (end, said) = try build(givenHost: host)
    #expect(end == .exited(1), "\(said)")
    #expect(
      said.hasPrefix(
        "error: the build setting NOTES_SERVER_HOST is \"\(host)\", which is no host alone: "
          + "have the line \"NOTES_SERVER_HOST = <the host alone, with no https://>\" in "),
      "\(said)")
  }

  @Test(arguments: ["notes.example.com", "Notes-1.example.com", "127.0.0.1"])
  func aBuildThatIsGivenAHostGoesOnAndNamesIt(host: String) throws {
    let (end, said) = try build(givenHost: host)
    #expect(end == .exited(0), "\(said)")
    #expect(said == "note: this Release build asks \(host)")
  }
}
