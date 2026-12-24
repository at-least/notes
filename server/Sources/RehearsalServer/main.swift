import Foundation
import Logging
import NIOPosix
import NotesHTTP
import NotesStore

/// What the program was asked for.
private struct Start {
  static let usage = """
    usage: notes-rehearsal <database> [<host> [--until-input-ends]]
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
    guard !host.hasPrefix("-"), !endsWithItsInput || arguments[2] == "--until-input-ends"
    else { return nil }
  }
}

/// The server of the app's rehearsal and of the server's own tests, at a port the system picks, until it is told to stop.
/// It says the port in its log line, which both read.
@main
struct RehearsalServer {
  static func main() async {
    guard let start = Start(Array(CommandLine.arguments.dropFirst())) else {
      FileHandle.standardError.write(Data((Start.usage + "\n").utf8))
      exit(2)
    }
    let log = Logger(label: "notes-rehearsal")
    do {
      try await withStore(path: start.database, log: log) { store in
        let server = Server(store: store, epoch: .make(), now: wallClock, log: log)
        let listening = try await listen(
          server, host: start.host, port: 0, on: MultiThreadedEventLoopGroup.singleton,
          bounds: .served, logger: log
        ) { port in
          log.info("listening on \(start.host):\(port)")
        }
        if start.endsWithItsInput {
          // A read of it blocks, so it has a thread of its own
          Thread.detachNewThread {
            while !FileHandle.standardInput.availableData.isEmpty {}
            log.info("the standard input ended: stopping")
            Task { await listening.stop() }
          }
        }
        try await listening.run()
      }
    } catch {
      log.critical("serve: \(String(describing: error))")
      exit(1)
    }
  }
}
