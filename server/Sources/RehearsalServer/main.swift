import Foundation
import Logging
import NIOPosix
import NotesHTTP
import NotesStore

/// The server of the app's rehearsal and of the server's own tests: `notes-rehearsal <database>` serves on every
/// interface, at a port the system picks, until it is told to stop. It says the port in its log line, which both read.
@main
struct RehearsalServer {
  static func main() async {
    let log = Logger(label: "notes-rehearsal")
    let arguments = CommandLine.arguments
    guard arguments.count == 2 else {
      log.critical("usage: notes-rehearsal <database>")
      exit(2)
    }
    do {
      try await withStore(path: arguments[1], log: log) { store in
        let server = Server(store: store, epoch: .make(), now: wallClock, log: log)
        let listening = try await listen(
          server, host: "0.0.0.0", port: 0, on: MultiThreadedEventLoopGroup.singleton,
          bounds: .served, logger: log
        ) { port in
          log.info("listening on 0.0.0.0:\(port)")
        }
        try await listening.run()
      }
    } catch {
      log.critical("serve: \(String(describing: error))")
      exit(1)
    }
  }
}
