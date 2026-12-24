import Foundation
import Testing

/// `notes-rehearsal`: the server as a program with a process of its own, for what only a process shows, its end at its
/// unit's signal and its memory.
struct ServerProgram: Sendable {
  let client: Client
  private let process: Process
  private let ending: Task<Int32, Never>
  /// The program ends once it is closed, which the system does too where this process is killed.
  private let input: FileHandle

  /// Starts the program on the database at `path`, runs `test` once it listens, and returns or throws once it ended:
  /// whatever happens after its start, it is stopped. `started` is given the process's id before the program is waited
  /// for.
  static func run(
    database path: String, started: (_ process: Int32) async -> Void = { _ in },
    _ test: (ServerProgram) async throws -> Void
  ) async throws {
    let process = Process()
    process.executableURL = try builtProgram(named: "notes-rehearsal")
    process.arguments = [path, "127.0.0.1", "--until-input-ends"]
    let input = Pipe()
    process.standardInput = input
    // Its log
    let output = Pipe()
    process.standardError = output
    let (parts, part) = AsyncStream.makeStream(of: Data.self)
    output.fileHandleForReading.readabilityHandler = { handle in
      let some = handle.availableData
      // Of no bytes once the program has closed it
      if some.isEmpty {
        handle.readabilityHandler = nil
        part.finish()
      } else {
        part.yield(some)
      }
    }
    let (statuses, status) = AsyncStream.makeStream(of: Int32.self)
    process.terminationHandler = { ended in
      status.yield(
        ended.terminationReason == .exit ? ended.terminationStatus : -ended.terminationStatus)
      status.finish()
    }
    try process.run()
    let ending = Task {
      for await status in statuses { return status }
      return Int32.min
    }
    do {
      await started(process.processIdentifier)
      let port = try await port(saidIn: parts)
      // What the program said before the cancellation is read all the same
      try Task.checkCancellation()
      let program = ServerProgram(
        client: Client(baseURL: try #require(URL(string: "http://127.0.0.1:\(port)"))),
        process: process, ending: ending, input: input.fileHandleForWriting)
      try await test(program)
    } catch {
      await end(process, input.fileHandleForWriting, ending)
      throw error
    }
    await end(process, input.fileHandleForWriting, ending)
  }

  /// Sends the program SIGTERM alone, as its unit's stop does, and returns once it ended: with its exit status, or the
  /// signal that ended it as a number below 0. Where the signal does not end it, a test's time limit does: the program's
  /// input is closed once the test is cancelled.
  func stop() async -> Int32 {
    process.terminate()
    return await withTaskCancellationHandler {
      await ending.value
    } onCancel: {
      Self.close(input)
    }
  }

  /// Ends the program, wherever its start or its test came to, and returns once it ended. Its input is closed beside the
  /// signal, as a signal that comes while the program begins to take signals may be lost, and the end of the input is not.
  private static func end(
    _ process: Process, _ input: FileHandle, _ ending: Task<Int32, Never>
  ) async {
    if process.isRunning {
      process.terminate()
      close(input)
    }
    _ = await ending.value
  }

  private static func close(_ input: FileHandle) {
    do {
      try input.close()
    } catch {
      Issue.record("the program's input was not closed: \(error)")
    }
  }

  /// Ends the program's standard input, as the system does where this process is killed, and returns once the program
  /// ended, as `stop` does.
  func endInput() async throws -> Int32 {
    try input.close()
    return await ending.value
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

  private static func port(saidIn parts: AsyncStream<Data>) async throws -> Int {
    var log = ""
    for await part in parts {
      log += String(decoding: part, as: UTF8.self)
      if let said = log.firstMatch(of: /listening on 127\.0\.0\.1:(\d+)\n/) {
        return try #require(Int(said.1), "the port in \(said.0)")
      }
    }
    try Task.checkCancellation()
    throw DidNot("notes-rehearsal ended before it listened, and logged: \(log)")
  }

  /// A program of this package, which `swift build --build-tests` puts into the folder of the built tests.
  private static func builtProgram(named name: String) throws -> URL {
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
}
