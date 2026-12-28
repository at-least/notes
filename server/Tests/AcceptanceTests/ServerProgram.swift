import Deployment
import Foundation
import Subprocess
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
  private let process: Int32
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
      let (process, epoch, port) = try await start.untilItListens(started)
      // What the program said before the cancellation is read all the same
      try Task.checkCancellation()
      let client = Client(
        baseURL: try #require(URL(string: "http://127.0.0.1:\(port)")), epoch: epoch)
      try await test(ServerProgram(client: client, epoch: epoch, process: process, start: start))
    } catch {
      await start.end()
      throw error
    }
    await start.end()
  }

  /// Runs the program `name` with `words`, which are to have it end by itself, and returns how it ended. One that listens
  /// in place of that is stopped, and its log is thrown: it would serve on with nobody to end it.
  static func ended(_ name: String, _ words: [String]) async throws -> Ended {
    let start = try Start(name, words)
    if let listening = await start.logOnceItListens() {
      await start.end()
      throw DidNot("\(name) \(words) did not end by itself but listened, and logged: \(listening)")
    }
    return try await start.ended()
  }

  /// Sends the program SIGTERM alone, as its unit's stop does, and returns how it ended.
  func stop() async throws -> Ended {
    start.orders.yield(.sendSIGTERM)
    return try await start.ended()
  }

  /// Ends the program's standard input alone, as the system does where this process is killed, and returns how it ended.
  func endInput() async throws -> Ended {
    closeInput()
    return try await start.ended()
  }

  /// `endInput` for a program that goes on after it: nothing is waited for.
  func closeInput() {
    start.orders.yield(.endInput)
  }

  /// Writes `bytes`, `times` over, on the program's standard input, and returns once all are written. Where the program has ended
  /// before that, or ends in the middle of it, this throws how it ended.
  func write(_ bytes: [UInt8], times: Int = 1) async throws {
    let (written, done) = AsyncStream.makeStream(of: Void.self)
    start.orders.yield(.write(bytes, times: times, done: done))
    start.finishOnceItHasEnded(done)
    for await _ in written { return }
    let ended = try await start.ended()
    throw DidNot(
      "the program ended with \(ended.status) before its input was written, and logged: \(ended.log)"
    )
  }

  #if os(Linux)
    /// The most memory the program has had at once since it started, in bytes. macOS has no file that says it.
    func peakMemory() throws -> Int {
      let status = try String(contentsOfFile: "/proc/\(process)/status", encoding: .utf8)
      let said = try #require(
        status.firstMatch(of: /VmHWM:\s+(\d+) kB/), "the peak in the program's status: \(status)")
      return try #require(Int(said.1)) * 1024
    }
  #endif
}

/// The line by which a program itself says that it listens, or nil where `log` has not come to it: the first whole line of
/// its own from the framework's `listening on` line on, whatever it says. The framework logs that line once the socket is
/// bound and then has the program say its own, before it takes a connection (Hummingbird's Server.swift, 2.29.0), so none
/// but the framework's own come between the two.
func ownLineOfListening(in log: String) -> Substring? {
  log.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
    .drop { !$0.contains("listening on") }
    .first { !$0.contains("[HummingbirdCore]") }
}

/// Has a write into a pipe that nobody reads any more be refused with EPIPE for good, once this is asked for: the system's own
/// way is SIGPIPE, which ends the whole process of the tests, and Subprocess leaves that as it is. What the tests start is not
/// changed by it, as Subprocess gives each program the system's own way back for every signal.
let aPipeNobodyReadsIsAnError: Void = { _ = signal(SIGPIPE, SIG_IGN) }()

extension StandardInputWriter {
  /// Writes `bytes`, `times` over, and says whether the program's input took them all. It does not where the program ends first,
  /// which comes in two ways. It throws where the input was ended before, a mistake of the test.
  func takesAll(of bytes: [UInt8], times: Int = 1) async throws -> Bool {
    do {
      for _ in 0..<times {
        // Fewer are written, with no error, once Subprocess knows of the end
        guard try await write(bytes) == bytes.count else { return false }
      }
      return true
    } catch let error where error.underlyingError != nil {
      // The system's refusal: the pipe lost its reader before Subprocess knew of the end. Which error it is can be asked only with
      // swift-system imported
      return false
    }
  }
}

/// A program that was started, its log as it comes and its end.
private struct Start: Sendable {
  enum Order {
    case sendSIGTERM, endInput
    /// `done` yields once all is written, and is finished without that where the program took less or has ended.
    case write([UInt8], times: Int, done: AsyncStream<Void>.Continuation)
  }

  /// What the program has come to so far: its process, and all it logged.
  private struct Course {
    let process: Int32
    let log: String

    /// Whether a line says that it listens, the framework's or its own.
    var listens: Bool { log.contains("listening on") }
  }

  let name: String
  let orders: AsyncStream<Order>.Continuation
  /// The newest of the program's course, after each change of it. It ends once the program has closed its log, or did not
  /// start.
  private let courses: AsyncStream<Course>
  private let running: Task<Ended, any Error>

  /// The program ends with the task that runs it: at a cancellation it is sent SIGTERM, and SIGKILL where that does not end it.
  /// Foundation's Process is no way to start it: with some 1,350 files open, as the tests side by side have, that of Swift
  /// 6.4.3 reads past the end of its list of them, and now and then the whole test process crashes.
  init(_ name: String, _ words: [String]) throws {
    _ = aPipeNobodyReadsIsAnError
    self.name = name
    let program = try builtProgram(named: name, toStartWith: words).path
    let (orders, order) = AsyncStream.makeStream(of: Order.self)
    self.orders = order
    let (courses, course) = AsyncStream.makeStream(
      of: Course.self, bufferingPolicy: .bufferingNewest(1))
    self.courses = courses
    running = Task {
      defer { course.finish() }
      // By env, which takes a path as it is: Subprocess takes one only as a type of swift-system's
      let ended = try await Subprocess.run(
        .name("env"), arguments: Arguments([program] + words), platformOptions: endedWhenCancelled,
        input: .inputWriter, output: .discarded, error: .sequence
      ) { execution in
        let process = execution.processIdentifier.value
        course.yield(Course(process: process, log: ""))
        return try await withThrowingTaskGroup(of: Void.self) { group in
          group.addTask {
            do {
              for await order in orders {
                switch order {
                case .sendSIGTERM: try execution.send(signal: .terminate)
                case .endInput: try await execution.standardInputWriter.finish()
                case .write(let bytes, let times, let done):
                  defer { done.finish() }
                  if try await execution.standardInputWriter.takesAll(of: bytes, times: times) {
                    done.yield()
                  }
                }
              }
            } catch {
              // The log is read until the program ends, which the order that failed may have been to bring about
              await execution.teardown(using: endedWhenCancelled.teardownSequence)
              throw error
            }
          }
          var log = Data()
          for try await some in execution.standardError {
            unsafe some.withUnsafeBytes { unsafe log.append(contentsOf: $0) }
            course.yield(Course(process: process, log: String(decoding: log, as: UTF8.self)))
          }
          group.cancelAll()
          try await group.waitForAll()
          return String(decoding: log, as: UTF8.self)
        }
      }
      return Ended(status: ended.terminationStatus.number, log: ended.closureResult)
    }
  }

  /// Finishes `done` once the program has ended, as nobody takes an order then: a stream that is only let go of does not end.
  func finishOnceItHasEnded(_ done: AsyncStream<Void>.Continuation) {
    Task {
      _ = await running.result
      done.finish()
    }
  }

  /// Returns what the program says of itself once it listens. `started` is given its process once it has one. Where its own
  /// line of that reads otherwise than wanted, it is thrown with the log: the program serves on, and no other would come.
  func untilItListens(_ started: (_ process: Int32) async -> Void) async throws
    -> (process: Int32, epoch: String, port: Int)
  {
    var isStarted = false
    for await course in courses {
      if !isStarted { await started(course.process) }
      isStarted = true
      if let line = ownLineOfListening(in: course.log) {
        guard
          let said = line.firstMatch(
            of: /epoch ([0-9a-f]{32}) listening on 127\.0\.0\.1:(\d+)(,|$)/),
          let port = Int(said.2)
        else {
          throw DidNot(
            "say \"epoch <32 hex> listening on 127.0.0.1:<port>\" in the line by which \(name) listens: \(line); its log: \(course.log)"
          )
        }
        return (course.process, String(said.1), port)
      }
    }
    try Task.checkCancellation()
    let ended = try await ended()
    throw DidNot("\(name) ended with \(ended.status) before it listened, and logged: \(ended.log)")
  }

  /// Returns the log once the program listens, or nil once it closed its log and never did.
  func logOnceItListens() async -> String? {
    for await course in courses where course.listens {
      return course.log
    }
    return nil
  }

  /// Returns once the program ended. Where it goes on, the cancellation of the test, as at its time limit, ends it, which is
  /// thrown.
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

/// Why no test may start the program `name` with `words`, or nil where one may. No program is given the deployed database's
/// path, as one may make a database where none is. What the words of `notes` come to is asked of the code it reads them with:
/// where that is the deployed database or port none starts it, also where that code is broken.
func refusalToStart(_ name: String, with words: [String]) -> String? {
  guard let deployed = Words([]) else {
    return "`Words([])` is refused, so which database and port are the deployed ones is not known"
  }
  // Words that notes does not take have it end before it opens anything
  let asked = name == "notes" ? Words(words) : nil
  guard let asked else {
    guard words.contains(where: { $0.contains(deployed.database) }) else { return nil }
    return
      "\(words) hold the deployed server's database, \(deployed.database): a test names a database of its own"
  }
  guard asked.database == deployed.database || asked.port == deployed.port else { return nil }
  return
    "\(words) come to \(asked.database) and the port \(asked.port), of which one or both are the deployed server's: "
    + "a test names a database of its own by --trial"
}

/// A program of this package, which `swift build --build-tests` puts into the folder of the built tests.
/// The release build of `notes` where the gate's step names one, which is to be there. It is given for the words it is to be
/// started with, and for none that `refusalToStart` refuses.
func builtProgram(named name: String, toStartWith words: [String]) throws -> URL {
  if let refusal = refusalToStart(name, with: words) { throw DidNot("start \(name): \(refusal)") }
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
