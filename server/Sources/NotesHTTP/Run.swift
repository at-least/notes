import Foundation
public import Logging
public import NIOCore
import NotesStore

/// One start of the server as a program, over the database at `path`, until a signal stops it; returns once the database is
/// closed. Its log says what it opened, that it listens and under which epoch, and how long it ran. The epoch stands before
/// the address, as the app's rehearsal takes what follows the last colon of that line for the port.
///
/// Where the database's files were lost under it, or it is damaged or not what the store left, it is not closed, and this
/// throws: the program then ends by `exit` with the status that `exitStatus(of:)` gives.
///
/// `newOneBy` is the command that makes a new database at `path`, which the refusal of a missing one names.
/// `revision` is what the program says it was built from, where it knows it. `endsWithItsInput` has the end of the standard
/// input stop it too, as does a read of it that fails.
public func serveUntilStopped(
  databaseAt path: String, newOneBy command: String, host: String, port: Int,
  builtFrom revision: String?,
  endsWithItsInput: Bool, on eventLoops: any EventLoopGroup, log: Logger
) async throws {
  let started = ContinuousClock.now
  try await withStore(path: path, newOneBy: command, log: log) { store in
    let epoch = Epoch.make()
    let server = Server(store: store, epoch: epoch, now: wallClock, log: log)
    let built = revision.map { ", built from \($0)" } ?? ""
    let listening = try await listen(
      server, host: host, port: port, on: eventLoops, bounds: .served, logger: log
    ) { port in
      log.info("epoch \(epoch) listening on \(host):\(port)\(built)")
    }
    if endsWithItsInput {
      // A read of it blocks, so it has a thread of its own
      Thread.detachNewThread {
        do {
          // What comes is dropped, one bounded read at a time. `availableData` would trap where the read fails
          while try FileHandle.standardInput.read(upToCount: 65_536)?.isEmpty == false {}
          log.info("the standard input ended: stopping")
        } catch {
          log.error("the standard input could not be read: \(error): stopping")
        }
        Task { await listening.stop() }
      }
    }
    try await listening.run()
  }
  let ran = Int((ContinuousClock.now - started) / .seconds(1))
  log.info("stopped after \(ran)s: the database at \(path) is closed")
}
