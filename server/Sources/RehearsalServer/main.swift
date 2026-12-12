import Foundation
import Logging
import NotesHTTP
import NotesStore

/// The app's rehearsal's server: `notes-rehearsal <database>` serves on every interface, at a port the system picks,
/// until it is killed. It says the port in its log line, which the rehearsal reads.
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
            let store = try await Store(path: arguments[1])
            let server = Server(store: store, now: wallClock, log: log)
            let listening = try await listen(server, host: "0.0.0.0", port: 0, logger: log) { port in
                log.info("listening on 0.0.0.0:\(port)")
            }
            try await listening.run()
        } catch {
            log.critical("serve: \(String(describing: error))")
            exit(1)
        }
    }
}
