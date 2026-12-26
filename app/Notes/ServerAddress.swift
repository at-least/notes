import Foundation
import NotesLog

/// The server's address, made of the host that the build setting `NOTES_SERVER_HOST` puts into the app's Info.plist.
enum ServerAddress {
  static let infoKey: StaticString = "NotesServerHost"

  struct NoHost: ErrorForTheLog {
    let found: String?

    /// Whoever reads it finds the text itself in the Info.plist.
    var lineInTheLog: LogLine {
      let held: LogLine = found.map { "\(lengthOf: $0)" } ?? "missing"
      return
        "the app was built without its server: \(ServerAddress.infoKey) in its Info.plist is \(held), and is to be a host alone, which the build setting NOTES_SERVER_HOST gives (app/server-host.sh)"
    }
  }

  static func url(host: String?) throws(NoHost) -> URL {
    guard let host, host.wholeMatch(of: /[A-Za-z0-9.\-]+/) != nil,
      let url = URL(string: "https://\(host)")
    else {
      throw NoHost(found: host)
    }
    return url
  }
}
