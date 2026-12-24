import Foundation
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
  private let process: Process
  private let ending: Task<Ended, Never>
  private let input: Input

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
      await started(start.process.processIdentifier)
      let (epoch, port) = try await start.epochAndPort()
      // What the program said before the cancellation is read all the same
      try Task.checkCancellation()
      let program = ServerProgram(
        client: Client(baseURL: try #require(URL(string: "http://127.0.0.1:\(port)"))),
        epoch: epoch, process: start.process, ending: start.ending, input: start.input)
      try await test(program)
    } catch {
      await start.end()
      throw error
    }
    await start.end()
  }

  /// Runs the program `name` with `words`, which are to have it end by itself, and returns how it ended. Where it does not, a
  /// test's time limit ends it.
  static func ended(_ name: String, _ words: [String]) async throws -> Ended {
    let start = try Start(name, words)
    let ended = await withTaskCancellationHandler {
      await start.ending.value
    } onCancel: {
      start.askToEnd()
    }
    start.input.close()
    try Task.checkCancellation()
    return ended
  }

  /// Sends the program SIGTERM alone, as its unit's stop does, and returns how it ended. Where the signal does not end it, a
  /// test's time limit does: the program's input is closed once the test is cancelled.
  func stop() async -> Ended {
    process.terminate()
    return await withTaskCancellationHandler {
      await ending.value
    } onCancel: {
      input.close()
    }
  }

  /// Ends the program's standard input, as the system does where this process is killed, and returns how the program ended.
  /// Where that does not end it, a test's time limit does: it is sent SIGTERM once the test is cancelled.
  func endInput() async -> Ended {
    input.close()
    return await withTaskCancellationHandler {
      await ending.value
    } onCancel: {
      process.terminate()
    }
  }

  #if os(Linux)
    /// The most memory the program has had at once since it started, in bytes. macOS has no file that says it.
    func peakMemory() throws -> Int {
      let status = try String(
        contentsOfFile: "/proc/\(process.processIdentifier)/status", encoding: .utf8)
      let said = try #require(
        status.firstMatch(of: /VmHWM:\s+(\d+) kB/), "the peak in the program's status: \(status)")
      return try #require(Int(said.1)) * 1024
    }
  #endif
}

/// A program's standard input. A server on trial ends once it is closed, which the system does too where this process is
/// killed.
private final class Input: Sendable {
  /// Nil once it is closed: a test's end may close it after the test has.
  private let open: Mutex<FileHandle?>

  init(_ handle: FileHandle) { open = Mutex(handle) }

  func close() {
    let handle = open.withLock { open in
      defer { open = nil }
      return open
    }
    do {
      try handle?.close()
    } catch {
      Issue.record("the program's input was not closed: \(error)")
    }
  }
}

/// A program that was started, its log as it comes and its end.
private struct Start: Sendable {
  private final class Log: Sendable {
    let bytes = Mutex(Data())
    var text: String { bytes.withLock { String(decoding: $0, as: UTF8.self) } }
  }

  let name: String
  let process: Process
  let input: Input
  let ending: Task<Ended, Never>
  private let log = Log()
  /// One for each part of the log, which `log` then holds. It ends once the program has closed its log.
  private let parts: AsyncStream<Void>

  init(_ name: String, _ words: [String]) throws {
    self.name = name
    process = Process()
    process.executableURL = try builtProgram(named: name)
    process.arguments = words
    let input = Pipe()
    process.standardInput = input
    self.input = Input(input.fileHandleForWriting)
    let output = Pipe()
    process.standardError = output
    let (parts, part) = AsyncStream.makeStream(of: Void.self)
    self.parts = parts
    let (closes, closed) = AsyncStream.makeStream(of: Void.self)
    let log = log
    output.fileHandleForReading.readabilityHandler = { handle in
      let some = handle.availableData
      // Of no bytes once the program has closed it
      if some.isEmpty {
        handle.readabilityHandler = nil
        part.finish()
        closed.finish()
      } else {
        log.bytes.withLock { $0 += some }
        part.yield()
      }
    }
    let (statuses, status) = AsyncStream.makeStream(of: Int32.self)
    process.terminationHandler = { ended in
      status.yield(
        ended.terminationReason == .exit ? ended.terminationStatus : -ended.terminationStatus)
      status.finish()
    }
    try process.run()
    ending = Task {
      var ended = Int32.min
      for await status in statuses { ended = status }
      // The end of its log may be read after its end
      for await _ in closes {}
      return Ended(status: ended, log: log.text)
    }
  }

  /// What the program says of itself once it listens.
  func epochAndPort() async throws -> (epoch: String, port: Int) {
    for await _ in parts {
      if let line = log.text.firstMatch(
        of: /epoch ([0-9a-f]{32}) listening on 127\.0\.0\.1:(\d+)[,\n]/)
      {
        return (String(line.1), try #require(Int(line.2), "the port in \(line.0)"))
      }
    }
    try Task.checkCancellation()
    throw DidNot("\(name) ended before it listened, and logged: \(log.text)")
  }

  /// Its input is closed beside the signal, as a signal that comes while the program begins to take signals may be lost, and
  /// the end of the input is not.
  func askToEnd() {
    guard process.isRunning else { return }
    process.terminate()
    input.close()
  }

  /// Ends the program, wherever its start or its test came to, and returns once it ended.
  func end() async {
    askToEnd()
    _ = await ending.value
  }
}

/// A program of this package, which `swift build --build-tests` puts into the folder of the built tests.
private func builtProgram(named name: String) throws -> URL {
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
