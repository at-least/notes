import CBuild
import Deployment
import Foundation
import Logging
import NIOPosix
import NotesHTTP
import NotesStore

/// The deployed server. The gate runs the very file that is deployed on trial, so what it changes there, the database and the
/// port, is a word of the call.
@main
struct Notes {
  static func main() async {
    let given = Array(CommandLine.arguments.dropFirst())
    guard let words = Words(given) else {
      let said = given.map { "\"\($0)\"" }.joined(separator: " ")
      FileHandle.standardError.write(
        Data("notes was given \(said), and takes \(Words.usage)\n".utf8))
      exit(2)
    }
    let log = Logger(label: "notes")
    do {
      if words.makesNewDatabase {
        try await makeNewDatabase(at: words.database, log: log)
      } else {
        try await serveUntilStopped(
          databaseAt: words.database, newOneBy: words.newDatabaseCommand, host: listenHost,
          port: words.port,
          // notes_revision answers a pointer to a string constant of the binary, which outlives every read of it
          builtFrom: unsafe String(cString: notes_revision()),
          endsWithItsInput: words.trialDatabase != nil, on: MultiThreadedEventLoopGroup.singleton,
          log: log)
      }
    } catch {
      let asked = words.makesNewDatabase ? "make-new-database" : "serve"
      log.critical("\(asked): \(String(describing: error))")
      // Nobody but a person makes a database, so there is no unit to tell
      exit(words.makesNewDatabase ? 1 : exitStatus(of: error))
    }
  }
}
