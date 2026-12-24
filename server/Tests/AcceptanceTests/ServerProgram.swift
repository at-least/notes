import Foundation
import Subprocess
import Synchronization
import Testing

/// How a program ended: its exit status, or the signal that ended it as a number below 0, and all it logged.
struct Ended: Sendable {
  let status: Int32
  let log: String

  var lines: [Substring] { log.split(separator: "\n") }
}

/// A program of this package with a process of its own, for what only a process shows: its words, its end at its unit's
/// signal, its log and its memory.
struct ServerProgram: Sendable {
  let client: Client
  /// The epoch of this start, as the log says it.
  let epoch: String
  private let start: Start

  /// The deployed server on trial, on the database at `path`, which is to be there. Otherwise as the `run` below.
  static func run(
    database path: String, started: (_ process: Int32) async -> Void = { _ in },
    _ test: (ServerProgram) async throws -> Void
  ) async throws {
    try await run("notes", ["--trial", path], started: started, test)
  }

  /// Starts the program `name` with `words`, runs `test` once it listens, and returns or throws once it ended: whatever
  /// happens after its start, it is stopped. `started` is given the process's id before the program is waited for.
  static func run(
    _ name: String, _ words: [String], started: (_ process: Int32) async -> Void = { _ in },
    _ test: (ServerProgram) async throws -> Void
  ) async throws {
    let start = try Start(name, words)
    do {
      await started(try await start.process())
      let (epoch, port) = try await start.epochAndPort()
      // What the program said before the cancellation is read all the same
      try Task.checkCancellation()
      let client = Client(baseURL: try #require(URL(string: "http://127.0.0.1:\(port)")))
      try await test(ServerProgram(client: client, epoch: epoch, start: start))
    } catch {
      await start.end()
      throw error
    }
    await start.end()
  }

  /// Runs the program `name` with `words`, which are to have it end by itself, and returns how it ended.
  static func ended(_ name: String, _ words: [String]) async throws -> Ended {
    try await Start(name, words).ended()
  }

  /// Sends the program SIGTERM alone, as its unit's stop does, and returns how it ended.
  func stop() async throws -> Ended {
    start.orders.yield(.sendSIGTERM)
    return try await start.ended()
  }

  /// Ends the program's standard input alone, as the system does where this process is killed, and returns how it ended.
  func endInput() async throws -> Ended {
    start.orders.yield(.endInput)
    return try await start.ended()
  }

  #if os(Linux)
    /// The most memory the program has had at once since it started, in bytes. macOS has no file that says it.
    func peakMemory() async throws -> Int {
      let status = try String(
        contentsOfFile: "/proc/\(try await start.process())/status", encoding: .utf8)
      let said = try #require(
        status.firstMatch(of: /VmHWM:\s+(\d+) kB/), "the peak in the program's status: \(status)")
      return try #require(Int(said.1)) * 1024
    }
  #endif
}

/// A program that was started, its log as it comes and its end.
private struct Start: Sendable {
  enum Order { case sendSIGTERM, endInput }

  /// What the program has come to so far. Each wait for a part of it looks again at every change.
  private final class Course: Sendable {
    let process = Mutex<Int32?>(nil)
    let bytes = Mutex(Data())
    var log: String { bytes.withLock { String(decoding: $0, as: UTF8.self) } }
  }

  let name: String
  let orders: AsyncStream<Order>.Continuation
  private let course = Course()
  /// One for each change of `course`. It ends once the program has closed its log, or did not start.
  private let changes: AsyncStream<Void>
  private let running: Task<Ended, any Error>

  /// The program ends with the task that runs it: at a cancellation it is sent SIGTERM, and SIGKILL where that does not end it.
  /// Foundation's Process is no way to start it: with some 1,350 files open, as the tests side by side have, that of Swift
  /// 6.4.3 reads past the end of its list of them, and now and then the whole test process crashes.
  init(_ name: String, _ words: [String]) throws {
    self.name = name
    let program = try builtProgram(named: name).path
    let (orders, order) = AsyncStream.makeStream(of: Order.self)
    self.orders = order
    let (changes, change) = AsyncStream.makeStream(of: Void.self)
    self.changes = changes
    let course = course
    running = Task {
      defer { change.finish() }
      let ended = try await Subprocess.run(
        .name("env"), arguments: Arguments([program] + words), platformOptions: endedWhenCancelled,
        input: .inputWriter, output: .discarded, error: .sequence
      ) { execution in
        course.process.withLock { $0 = execution.processIdentifier.value }
        change.yield()
        try await withThrowingTaskGroup(of: Void.self) { group in
          group.addTask {
            for await order in orders {
              switch order {
              case .sendSIGTERM: try execution.send(signal: .terminate)
              case .endInput: try await execution.standardInputWriter.finish()
              }
            }
          }
          for try await some in execution.standardError {
            course.bytes.withLock { log in
              unsafe some.withUnsafeBytes { unsafe log.append(contentsOf: $0) }
            }
            change.yield()
          }
          group.cancelAll()
        }
      }
      return Ended(status: ended.terminationStatus.number, log: course.log)
    }
  }

  /// The process's id, once it has one.
  func process() async throws -> Int32 {
    if let process = course.process.withLock({ $0 }) { return process }
    for await _ in changes {
      if let process = course.process.withLock({ $0 }) { return process }
    }
    return try await notStarted("began")
  }

  /// What the program says of itself once it listens.
  func epochAndPort() async throws -> (epoch: String, port: Int) {
    for await _ in changes {
      if let line = course.log.firstMatch(
        of: /epoch ([0-9a-f]{32}) listening on 127\.0\.0\.1:(\d+)[,\n]/)
      {
        return (String(line.1), try #require(Int(line.2), "the port in \(line.0)"))
      }
    }
    return try await notStarted("listened")
  }

  private func notStarted<Value>(_ what: String) async throws -> Value {
    try Task.checkCancellation()
    let ended = try await ended()
    throw DidNot("\(name) ended with \(ended.status) before it \(what), and logged: \(ended.log)")
  }

  /// Returns once the program ended. Where it goes on, a test's time limit ends it, which is thrown.
  func ended() async throws -> Ended {
    let ended = try await withTaskCancellationHandler {
      try await running.value
    } onCancel: {
      running.cancel()
    }
    try Task.checkCancellation()
    return ended
  }

  /// Ends the program, wherever its start or its test came to, and returns once it ended.
  func end() async {
    running.cancel()
    _ = await running.result
  }
}

/// A program of this package, which `swift build --build-tests` puts into the folder of the built tests.
/// The release build of `notes` where the gate's step names one, which is to be there.
private func builtProgram(named name: String) throws -> URL {
  if name == "notes", let releaseBuild { return releaseBuild }
  let starts = [Bundle.main.executableURL, Bundle(for: Anchor.self).bundleURL].compactMap { $0 }
  for start in starts {
    var folder = start
    for _ in 0..<3 {
      folder.deleteLastPathComponent()
      let program = folder.appendingPathComponent(name)
      if FileManager.default.isExecutableFile(atPath: program.path) { return program }
    }
  }
  throw DidNot(
    "find \(name) in the three folders above any of \(starts.map(\.path)): run swift build --build-tests"
  )
}

private final class Anchor {}
