import Foundation
import ServerTestSupport
import Testing

/// `notes`, the program that is deployed, through its words, its log, its status and HTTP: its debug build, and in the gate's
/// step release-tests the very file that is deployed.
@Suite(.timeLimit(.minutes(1))) struct DeployedProgramTests {
  /// Its whole life as an install has it, on a database of its own.
  @Test func itServesOnlyADatabaseThatWasMadeForItAndItsLogSaysEachStartAndStop() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      let refused = try await ServerProgram.ended("notes", ["--trial", path])
      // What decides whether the next program starts ends the test here
      try #require(refused.status == 1)
      #expect(refused.lines.count == 1, "\(refused.log)")
      try #require(refused.log.contains(" serve: no file is at `\(path)`"), "\(refused.log)")
      try #require(!FileManager.default.fileExists(atPath: path))
      #expect(
        refused.log.contains(" `notes make-new-database --trial \(path)` is what makes one"),
        "\(refused.log)")

      let make = ["make-new-database", "--trial", path]
      let made = try await ServerProgram.ended("notes", make)
      try #require(made.status == 0, "\(made.log)")
      #expect(made.lines.count == 1, "\(made.log)")
      try #require(
        made.log.contains(" made a new, empty database at \(path) in "), "\(made.log)")
      let new = try Data(contentsOf: URL(fileURLWithPath: path))
      let again = try await ServerProgram.ended("notes", make)
      #expect(again.status == 1)
      #expect(again.lines.count == 1, "\(again.log)")
      #expect(
        again.log.contains(" make-new-database: something is at `\(path)` already, "),
        "\(again.log)")
      try #require(try Data(contentsOf: URL(fileURLWithPath: path)) == new)

      try await ServerProgram.run(database: path) { program async throws in
        #expect(try await program.client.send("GET", "/healthz").text == "ok\n")
        let versions = try await program.client.putNote(id: noteA, base: [:], blob: blobOf("v1"))
          .versions()
        #expect(versions == [program.epoch: 1])
        let page = try await program.client.changes(since: 0).decoded(ChangesAnswer.self)
        #expect(page?.epoch == program.epoch)
        #expect(page?.notes.map(\.blob) == [blobOf("v1")])
        try #require(try await program.client.putKeyring(base: 0, blob: blobOf("k")).status == 200)
        let ended = try await program.stop()
        #expect(ended.status == 0, "\(ended.log)")
        #expect(
          ended.log.contains(" opened the database at \(path): living notes: 0, keyring: none\n"),
          "\(ended.log)")
        #expect(
          ended.log.contains(/epoch [0-9a-f]{32} listening on 127\.0\.0\.1:\d+, built from \S+\n/),
          "\(ended.log)")
        let revision =
          releaseBuild == nil
          ? "dev" : try await output(of: "git", "-C", repository.path, "rev-parse", "HEAD")
        #expect(ended.log.contains(", built from \(revision)\n"), "\(ended.log)")
        #expect(
          ended.lines.last?.contains(/stopped after \d+s: the database at \S/) == true,
          "\(ended.log)")
        #expect(ended.lines.last?.hasSuffix(" \(path) is closed") == true, "\(ended.log)")
      }
      try await ServerProgram.run(database: path) { program async throws in
        let ended = try await program.stop()
        #expect(
          ended.log.contains(" opened the database at \(path): living notes: 1, keyring: yes\n"),
          "\(ended.log)")
      }
    }
  }

  #if os(Linux)
    /// The unit has no Swift toolchain at its path, and where the gate runs there is one, so that a file that needs its
    /// libraries runs there all the same.
    @Test(
      .enabled(if: releaseBuild != nil, "the debug build is linked to the toolchain's libraries"))
    func itNeedsNoLibraryButThoseOfTheSystemsBase() async throws {
      let file = try #require(releaseBuild)
      let needed = try await output(of: "ldd", file.path).split(separator: "\n").map {
        $0.drop { $0 == "\t" }.prefix { $0 != " " }
      }
      #expect(
        Set(needed) == [
          "linux-vdso.so.1", "libm.so.6", "libstdc++.so.6", "libgcc_s.so.1", "libc.so.6",
          "/lib64/ld-linux-x86-64.so.2",
        ])
    }
  #endif

  /// Which words it refuses, the unit tests of `Words` say. Were the last one here left unread, the words would come to the
  /// deployed database, and the harness would not start the program.
  @Test func itRefusesWordsItDoesNotKnowBeforeItOpensAnything() async throws {
    try await withTemporaryFolder { folder in
      let words = ["--trial", folder.appendingPathComponent("copy.db").path, "make-new-database"]
      let ended = try await ServerProgram.ended("notes", words)
      #expect(ended.status == 2)
      let said = words.map { "\"\($0)\"" }.joined(separator: " ")
      #expect(
        ended.lines.first
          == "notes was given \(said), and takes notes [make-new-database] [--trial <database>]",
        "\(ended.log)")
      #expect(!ended.log.contains(" notes: "), "a line of its log: \(ended.log)")
    }
  }
}

extension ServerAcceptance {
  /// The program that the app's rehearsal starts, on a path where a file may be or not.
  @Test func theRehearsalsProgramMakesItsDatabaseWhereNoneIsAndOpensTheOneThatIsThere() async throws
  {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("rehearsal.db").path
      for opened in ["living notes: 0", "living notes: 1"] {
        try await ServerProgram.run(
          "notes-rehearsal", [path, "127.0.0.1", "--until-input-ends"]
        ) { program async throws in
          _ = try await program.client.putNote(id: noteA, base: [:], blob: blobOf("v1"))
          let ended = try await program.stop()
          #expect(
            ended.log.contains(" opened the database at \(path): \(opened), "), "\(ended.log)")
          // As the rehearsal finds the port, in all that follows the words on each line that has them
          let listening = ended.lines.compactMap { $0.firstMatch(of: /listening on .*/)?.0 }
          let port = listening.joined(separator: "\n").split(separator: ":").last.map(String.init)
          #expect(port == program.client.baseURL.port.map(String.init), "\(ended.log)")
        }
      }
    }
  }

  @Test(
    arguments: [
      ([], "no word"), (["/no-such-folder/a.db", "--host"], "\"/no-such-folder/a.db\" \"--host\""),
      // Taken for a path, it would be in a folder that is not there, so that no file is left where the tests run
      (["--no-such-folder/a.db"], "\"--no-such-folder/a.db\""),
    ])
  func theRehearsalsProgramSaysTheWordsItWasGivenAndCannotTake(words: [String], said: String)
    async throws
  {
    let ended = try await ServerProgram.ended("notes-rehearsal", words)
    #expect(ended.status == 2)
    #expect(
      ended.lines.first
        == "notes-rehearsal was given \(said), and takes notes-rehearsal <database> [<host> [--until-input-ends]]",
      "\(ended.log)")
  }
}
