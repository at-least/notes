import Foundation
import Subprocess

/// Has a program end with the task that runs it, and what it started with it, as a script's stand-in that waits would go on
/// for good: once the task is cancelled they are sent SIGTERM, and SIGKILL where the program goes on for ten seconds after.
/// The signal goes to its process group, which is its own by the session and not that of the tests.
let endedWhenCancelled: PlatformOptions = {
  var options = PlatformOptions()
  options.createSession = true
  options.teardownSequence = [
    .gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: .seconds(10))
  ]
  return options
}()

extension TerminationStatus {
  /// The exit status, or the signal that ended the program as a number below 0.
  var number: Int32 {
    switch self {
    case .exited(let status): status
    case .signaled(let signal): -signal
    }
  }
}

/// A command that ended: its status, as `TerminationStatus.number` has it, and what it wrote to its output and its errors, in
/// the order it did.
struct CommandEnded: Sendable {
  let status: Int32
  let output: String
}

/// Runs `command`, found by the PATH, with `environment` alone where one is given. It is run by env, which takes a
/// name and a path alike.
func ended(_ command: [String], environment: [String: String]? = nil) async throws -> CommandEnded {
  let ended = try await Subprocess.run(
    .name("env"), arguments: Arguments(command), environment: variables(environment),
    platformOptions: endedWhenCancelled, output: .string(limit: 1 << 20),
    error: .combinedWithOutput)
  try Task.checkCancellation()
  return CommandEnded(status: ended.terminationStatus.number, output: ended.standardOutput)
}

/// The same, for a test that asks which of the two a command wrote to.
func endedWithItsErrorsApart(_ command: [String], environment: [String: String]? = nil)
  async throws -> (status: Int32, output: String, errors: String)
{
  let ended = try await Subprocess.run(
    .name("env"), arguments: Arguments(command), environment: variables(environment),
    platformOptions: endedWhenCancelled, output: .string(limit: 1 << 20),
    error: .string(limit: 1 << 20))
  try Task.checkCancellation()
  return (ended.terminationStatus.number, ended.standardOutput, ended.standardError)
}

/// Those alone where some are given, and the tests' own where none are.
private func variables(_ given: [String: String]?) -> Environment {
  guard let given else { return .inherit }
  return .custom(
    Dictionary(uniqueKeysWithValues: given.map { (Environment.Key(stringLiteral: $0), $1) }))
}

/// What `command` wrote, without its last line's end; one that fails is an error.
func output(of command: String...) async throws -> String {
  let ended = try await ended(command)
  guard ended.status == 0 else { throw DidNot("\(command): \(ended.status) \(ended.output)") }
  return ended.output.hasSuffix("\n") ? String(ended.output.dropLast()) : ended.output
}

/// Puts a program at `program`, which a script of a test's is to start, from its `text`: this process writes the text to a
/// file beside it, with no mode, and a child puts the program in place by `install -m 755`. Written by this process and
/// given its mode here, it failed now and then on Linux with "Text file busy": a child that another test forks at that
/// moment, a copy of this process, has the file open for writing until its own program begins, and Linux starts no such
/// file. The child has the tests' own PATH, as a stand-in may be named "install" where the program goes. The text stays
/// beside the program, so where a test lists or compares that folder, the program is written to another one.
func putProgram(_ text: String, at program: URL) async throws {
  let file = URL(fileURLWithPath: program.path + ".text")
  try Data(text.utf8).write(to: file)
  let ended = try await ended(["install", "-m", "755", file.path, program.path])
  guard ended.status == 0 else {
    throw DidNot("install did not put \(program.path) in place: \(ended.status) \(ended.output)")
  }
}
