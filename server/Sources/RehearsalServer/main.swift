import Foundation
import Logging
import NIOPosix
import NotesHTTP
import NotesStore
import ShellWord

/// What the program was asked for.
private struct Start {
  static let usage = """
    notes-rehearsal <database> [<host> [--until-input-ends]]
      <host>              the address to listen on; with none, every interface (0.0.0.0), as another machine's app asks
      --until-input-ends  stop once the standard input ends too, as it does where whoever started the program is gone
    """

  let database: String
  let host: String
  let endsWithItsInput: Bool

  init?(_ arguments: [String]) {
    guard (1...3).contains(arguments.count) else { return nil }
    database = arguments[0]
    host = arguments.count > 1 ? arguments[1] : "0.0.0.0"
    endsWithItsInput = arguments.count == 3
    // A flag in the place of a path would be the name of a new database, and an empty address is refused by the system only once
    // a database was made
    guard [database, host].allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") }),
      !endsWithItsInput || arguments[2] == "--until-input-ends"
    else { return nil }
  }
}

/// The server of the app's rehearsal, at a port the system picks, until it is told to stop. It says the port in its log
/// line, which the rehearsal reads. It makes its database where no file is.
@main
struct RehearsalServer {
  static func main() async {
    let given = Array(CommandLine.arguments.dropFirst())
    guard let start = Start(given) else {
      let said = given.isEmpty ? "no word" : given.map { "\"\($0)\"" }.joined(separator: " ")
      FileHandle.standardError.write(
        Data("notes-rehearsal was given \(said), and takes \(Start.usage)\n".utf8))
      exit(2)
    }
    let log = Logger(label: "notes-rehearsal")
    do {
      if !FileManager.default.fileExists(atPath: start.database) {
        try await makeNewDatabase(at: start.database, log: log)
      }
      try await serveUntilStopped(
        databaseAt: start.database,
        newOneBy: "notes-rehearsal \(start.database.asOneWordOfTheShell)", host: start.host,
        port: 0, builtFrom: nil,
        endsWithItsInput: start.endsWithItsInput, on: MultiThreadedEventLoopGroup.singleton,
        log: log)
    } catch {
      log.critical("serve: \(String(describing: error))")
      exit(exitStatus(of: error))
    }
  }
}
