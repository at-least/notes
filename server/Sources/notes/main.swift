import CBuild
import Foundation
import Logging
import NIOPosix
import NotesHTTP
import NotesStore

/// The one deployment's values, not settings: caddy is the only client, and it reaches the server on the loopback.
let listenHost = "127.0.0.1"
let listenPort = 8790
let databasePath = "/srv/db/notes/notes.db"

@main
struct Notes {
  static func main() async {
    let log = Logger(label: "notes")
    do {
      try await withStore(path: databasePath, log: log) { store in
        let server = Server(store: store, epoch: .make(), now: wallClock, log: log)
        // notes_revision answers a pointer to a string constant of the binary, which outlives every read of it
        let revision = unsafe String(cString: notes_revision())
        let listening = try await listen(
          server, host: listenHost, port: listenPort,
          on: MultiThreadedEventLoopGroup.singleton, bounds: .served, logger: log
        ) { port in
          log.info("listening on \(listenHost):\(port), built from \(revision)")
        }
        try await listening.run()
      }
    } catch {
      log.critical("serve: \(String(describing: error))")
      exit(1)
    }
  }
}
