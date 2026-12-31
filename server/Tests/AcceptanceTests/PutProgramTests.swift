import Foundation
import ServerTestSupport
import Testing

extension ServerAcceptance {
  /// Of this suite's own harness: a stand-in that `putProgram` puts in place starts at once, as a script of a test's starts it
  /// with no step in between (putProgram, CommandOutput.swift).
  @Test func aStandInThatPutProgramPutsInPlaceStartsAtOnce() async throws {
    try await withTemporaryFolder { folder in
      let program = folder.appendingPathComponent("says")
      try await putProgram("#!/bin/sh\necho \"called with $1\"\n", at: program)
      #expect(try await output(of: program.path, "once") == "called with once")
    }
  }

  /// Of this suite's own harness: where the child that puts the program in place fails, the test stops with what the child said,
  /// and nothing is at the program's path. The folder is made one that may not be written in: one that is not there would end
  /// the text's write, which is this process's own, before any child runs. The text's file is made beforehand, as that folder
  /// takes a write to a file that is there and makes none.
  @Test func whereTheChildOfPutProgramFailsTheTestStopsWithItsWords() async throws {
    if geteuid() == 0 {
      try Test.cancel("the tests run as root, who may write in any folder")
    }
    try await withTemporaryFolder { folder in
      let files = FileManager.default
      let programs = folder.appendingPathComponent("programs")
      try files.createDirectory(at: programs, withIntermediateDirectories: false)
      let program = programs.appendingPathComponent("says")
      try Data().write(to: URL(fileURLWithPath: program.path + ".text"))
      try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: programs.path)
      // So that the folder goes with the others once the test ends
      defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: programs.path) }
      let error = await #expect(throws: DidNot.self) {
        try await putProgram("#!/bin/sh\n:", at: program)
      }
      let said = "\(try #require(error))"
      #expect(said.hasPrefix("install did not put \(program.path) in place: "), "\(said)")
      #expect(said.contains("Permission denied"), "\(said)")
      #expect(!files.fileExists(atPath: program.path))
    }
  }
}
