import Foundation
import NotesStore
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
      try #require(refused.status == statusOfARefusedDatabase)
      #expect(refused.lines.count == 1, "\(refused.log)")
      try #require(refused.log.contains(" serve: no file is at `\(path)`"), "\(refused.log)")
      try #require(!FileManager.default.fileExists(atPath: path))
      #expect(
        refused.log.contains(" `notes make-new-database --trial '\(path)'` is what makes one"),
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

  /// What stands at a database's path as a start comes to it, and the words by which the start's line begins to say it. A file
  /// that is lost during the open itself is a unit test's (FileFormTests), as no other program can be made to take it just then.
  enum AtThePath: CaseIterable {
    case nothing, anEmptyFile, aLogAlone, aDatabaseWithNothingInIt, aDatabaseWithNoStamp, aLaterForm
    case noDatabase, aDamagedPage, aLinkToItself

    func put(at path: String) async throws {
      let file = URL(fileURLWithPath: path)
      switch self {
      case .nothing: break
      case .anEmptyFile: try Data().write(to: file)
      case .aLogAlone: try Data("a log".utf8).write(to: URL(fileURLWithPath: path + "-wal"))
      case .aDatabaseWithNothingInIt: try await statements(onTheDatabaseAt: path, isNew: true, [])
      case .aDatabaseWithNoStamp:
        try await statements(
          onTheDatabaseAt: path, isNew: true, ["CREATE TABLE notes (id TEXT PRIMARY KEY)"])
      case .aLaterForm:
        try await makeNewDatabase(at: path, log: silentLog)
        try await statements(onTheDatabaseAt: path, ["PRAGMA user_version = 2"])
      case .noDatabase: try Data("a text".utf8).write(to: file)
      case .aDamagedPage:
        try await makeNewDatabase(at: path, log: silentLog)
        var bytes = try Data(contentsOf: file)
        // The second page, which is the first of the notes
        bytes.replaceSubrange(4096..<8192, with: Data(repeating: 0xFF, count: 4096))
        try bytes.write(to: file)
      case .aLinkToItself:
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: path)
      }
    }

    func words(_ path: String) -> String {
      switch self {
      case .nothing: "no file is at `\(path)`"
      case .anEmptyFile: "an empty file is at `\(path)`"
      case .aLogAlone:
        "no database is at `\(path)`: the file is missing or empty, and the log (-wal) "
      case .aDatabaseWithNothingInIt: "\(path) is a database with nothing in it"
      case .aDatabaseWithNoStamp: "\(path) is not empty and has no form"
      case .aLaterForm: "\(path) is of form 2 "
      case .noDatabase: "cannot open `\(path)`: file is not a database"
      case .aLinkToItself: "SQLite cannot open `\(path)` (14)"
      case .aDamagedPage: "SQLite failed (11): a call on this database has met a damaged file: "
      }
    }

    /// Whether what is there is the refusal's reason, and not the way to it: the system does not follow a link to itself, as it
    /// opens no file where too many are open, and that may pass.
    var isRefusedForTheDatabase: Bool { self != .aLinkToItself }
  }

  /// The unit starts the server again after each other status (PLAN.md, "2. Deploy", step 3).
  @Test(arguments: AtThePath.allCases)
  func aStartEndsWithAStatusOfItsOwnWhereTheDatabaseIsRefusedAndLeavesItAsItWas(what: AtThePath)
    async throws
  {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await what.put(at: path)
      let before = what.isRefusedForTheDatabase ? try files(in: folder) : [:]
      let ended = try await ServerProgram.ended("notes", ["--trial", path])
      #expect(
        ended.status == (what.isRefusedForTheDatabase ? statusOfARefusedDatabase : 1),
        "\(ended.log)")
      #expect(ended.log.contains(" serve: \(what.words(path))"), "\(ended.log)")
      if what == .aDamagedPage {
        // The words for damage that a call has met do not say which statement met it
        #expect(
          ended.log.contains(
            ". The run itself ended in: SQLite failed (11): database disk image is malformed, for `SELECT "
          ), "\(ended.log)")
      }
      if what.isRefusedForTheDatabase {
        let after = try files(in: folder)
        for (name, bytes) in before { #expect(after[name] == bytes, "\(name)") }
      }
    }
  }

  /// The log was deleted under a server that runs. A second start would make another log, and the two would write over each
  /// other's rows.
  @Test func aStartBesideAServerWhoseLogIsLostEndsWithTheStatusOfARefusedDatabase() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await makeNewDatabase(at: path, log: silentLog)
      try await ServerProgram.run(database: path) { program async throws in
        _ = try await program.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
        try FileManager.default.removeItem(atPath: path + "-wal")
        let second = try await ServerProgram.ended("notes", ["--trial", path])
        #expect(second.status == statusOfARefusedDatabase, "\(second.log)")
        #expect(second.log.contains("(522)"), "\(second.log)")
      }
    }
  }

  /// As its unit's stop or a machine that shuts down ends it, though the log said not to. A close can write the log into another
  /// file, or into the one that was emptied, and delete the log at the path. No look tells a log that was emptied: what is asked
  /// of the database before the close meets it.
  @Test(arguments: LostUnderTheServer.allCases)
  func aServerEndedOnceItsFilesWereLostLeavesWhatIsAtThePathByteForByte(lost: LostUnderTheServer)
    async throws
  {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await makeNewDatabase(at: path, log: silentLog)
      try await ServerProgram.run(database: path) { program async throws in
        _ = try await program.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
        try lost.happens(toTheDatabaseAt: path)
        let left = try files(in: folder)
        let ended = try await program.stop()
        #expect(ended.status == statusOfARefusedDatabase, "\(ended.log)")
        // No row is in the `-shm` file, and each read writes into it, as the one before the close
        for name in ["notes.db", "notes.db-wal"] + (lost.isSeen ? ["notes.db-shm"] : []) {
          let now = try files(in: folder)[name]
          #expect(
            now == left[name],
            "\(name) has \(now?.count ?? 0) bytes after the end, wanted the \(left[name]?.count ?? 0) from before byte for byte"
          )
        }
        let last = try #require(ended.lines.last)
        let words = lost.isSeen ? lost.words(path) : "SQLite failed (522): "
        #expect(last.contains(" serve: \(words)"), "\(last)")
        #expect(
          last.contains(
            "https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database"),
          "\(last)")
      }
    }
  }

  /// The file was written over in its place, and then written back, so no look finds it lost by the end. The read that
  /// failed meanwhile is what tells.
  @Test func aServerThatMetADamagedFileIsEndedWithoutACloseThoughEveryFileIsAtItsPath()
    async throws
  {
    try await withTemporaryFolder { folder in
      let database = folder.appendingPathComponent("notes.db")
      try await makeNewDatabase(at: database.path, log: silentLog)
      let backup = try Data(contentsOf: database)
      try await ServerProgram.run(database: database.path) { program async throws in
        _ = try await program.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
        try overwrite(database, with: noDatabase)
        #expect(try await program.client.changes(since: 0).status == 500)
        try overwrite(database, with: backup)
        #expect(try await program.client.send("GET", "/healthz").status == 500)
        let left = try files(in: folder)
        let ended = try await program.stop()
        #expect(ended.status == statusOfARefusedDatabase, "\(ended.log)")
        #expect(ended.lines.last?.contains(" serve: SQLite failed (") == true, "\(ended.log)")
        #expect(try files(in: folder) == left)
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

  /// A person pastes the command that a refusal names. It is run in a shell, with a stand-in for the program that says each of
  /// its words on a line, as a word that was taken apart could be another path.
  @Test(arguments: [
    (program: "notes", before: ["--trial"], wanted: ["make-new-database", "--trial"]),
    ("notes-rehearsal", [], []),
  ])
  func theCommandThatARefusalNamesHasThePathForOneWordOfTheShell(
    program: String, before: [String], wanted: [String]
  ) async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("it's a $HOME.db").path
      try await AtThePath.aDatabaseWithNothingInIt.put(at: path)
      let ended = try await ServerProgram.ended(program, before + [path])
      let command = try #require(
        ended.log.firstMatch(of: /then `([^`]*)` makes one/).map { String($0.1) },
        "the command of the refusal: \(ended.log)")
      let standIn = folder.appendingPathComponent(program).path
      try Data("#!/bin/sh\nprintf '%s\\n' \"$@\"\n".utf8).write(to: URL(fileURLWithPath: standIn))
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standIn)
      let run = try await endedWithItsErrorsApart(
        ["sh", "-c", command], environment: ["PATH": "\(folder.path):/usr/bin:/bin", "HOME": "/"])
      #expect(
        run.output.split(separator: "\n").map(String.init) == wanted + [path],
        "\(command) in a shell: \(run)")
    }
  }

  /// No unit starts it, so whoever runs it by hand is told by the status alone that it failed. A start over the most of these ends
  /// with the status of a refused database.
  @Test(arguments: AtThePath.allCases.filter { $0 != .nothing })
  func aMakingThatIsRefusedEndsWithTheStatus1WhateverIsAtThePathAndChangesNothing(what: AtThePath)
    async throws
  {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await what.put(at: path)
      let before = what.isRefusedForTheDatabase ? try files(in: folder) : [:]
      let ended = try await ServerProgram.ended("notes", ["make-new-database", "--trial", path])
      #expect(ended.status == 1, "\(ended.log)")
      #expect(ended.log.contains(" make-new-database: "), "\(ended.log)")
      if what.isRefusedForTheDatabase { #expect(try files(in: folder) == before) }
    }
  }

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

  /// `notes` on trial has a port that the system picks, so its rehearsal is what can be given an address that cannot be had.
  @Test func aServerThatCannotListenEndsWithTheStatusAfterWhichItsUnitStartsItAgain() async throws {
    try await withTemporaryFolder { folder in
      let ended = try await ServerProgram.ended(
        "notes-rehearsal", [folder.appendingPathComponent("rehearsal.db").path, "a.invalid."])
      #expect(ended.status == 1, "\(ended.log)")
      #expect(ended.log.contains(" serve: cannot listen on a.invalid.:0: "), "\(ended.log)")
    }
  }

  @Test func neitherTheUnitOfThePlanNorADeployStartsAgainAfterTheStatusOfARefusedDatabase() throws {
    let plan = try String(
      contentsOf: repository.appendingPathComponent("PLAN.md"), encoding: .utf8)
    let said = plan.matches(of: /RestartPreventExitStatus=(\d+)/).map { Int32($0.1) }
    #expect(!said.isEmpty)
    #expect(said.allSatisfy { $0 == statusOfARefusedDatabase }, "\(said)")
    #expect(plan.contains("`Restart=on-failure`"))
    let deploy = try String(
      contentsOf: repository.appendingPathComponent("scripts/deploy.sh"), encoding: .utf8)
    #expect(
      deploy.matches(of: /\nrefused=(.*)/).map { String($0.1) } == ["\(statusOfARefusedDatabase)"])
  }

  /// What stands at the path of the server's database as a command of PLAN.md comes to it.
  enum AtTheDatabasesPath: CaseIterable {
    case noFile, anEmptyFile, aFileOfOneByte, aFileWithBytes, aFileWithBytesThatThisUserMayNotRead

    var bytes: Data? {
      switch self {
      case .noFile: nil
      case .anEmptyFile: Data()
      case .aFileOfOneByte: Data("x".utf8)
      case .aFileWithBytes, .aFileWithBytesThatThisUserMayNotRead: Data("SQLite format 3".utf8)
      }
    }
  }

  /// sqlite3 deletes the log beside an empty file, by `-readonly` too, and the rows that the log alone has with it; a file of one
  /// byte it takes for an empty one. So each command of PLAN.md that has sqlite3 open something is run here, without its ssh and
  /// with a stand-in for sqlite3 that says how it was called. A refusal is for the person at the command, and no row: it is all
  /// that the standard error has, and the standard output has nothing.
  @Test(arguments: AtTheDatabasesPath.allCases)
  func aCommandOfThePlanHasSqlite3OpenTheDatabaseOnlyWhereItsFileHasBytes(
    what: AtTheDatabasesPath
  ) async throws {
    if what == .aFileWithBytesThatThisUserMayNotRead, geteuid() == 0 {
      try Test.cancel("the tests run as root, who may read every file")
    }
    let plan = try String(
      contentsOf: repository.appendingPathComponent("PLAN.md"), encoding: .utf8)
    let prose = plan.replacing(/(?s)\n```.*?\n```/, with: "")
    let calls = prose.matches(of: /`[^`]*\bsqlite3 [^`]*`/).map { String($0.0) }
    try #require(!calls.isEmpty)
    for call in calls {
      let command = try #require(
        call.wholeMatch(of: /`ssh boss '([^']*)'`/).map { String($0.1) },
        "this test can run no command of another form, so nothing holds that this one looks at the file first: \(call)"
      )
      try await withTemporaryFolder { folder in
        let path = folder.appendingPathComponent("notes.db").path
        try what.bytes?.write(to: URL(fileURLWithPath: path))
        if what == .aFileWithBytesThatThisUserMayNotRead {
          try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        }
        let programs = folder.appendingPathComponent("programs")
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: false)
        let standIn = programs.appendingPathComponent("sqlite3").path
        try Data("#!/bin/sh\necho \"called with $1 $2\"\n".utf8).write(
          to: URL(fileURLWithPath: standIn))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standIn)
        let ended = try await endedWithItsErrorsApart(
          ["sh", "-c", command.replacing("/srv/db/notes/notes.db", with: path)],
          environment: ["PATH": "\(programs.path):/usr/bin:/bin"])
        if what == .aFileWithBytes {
          #expect(ended.status == 0, "\(ended.errors)")
          #expect(ended.output == "called with -readonly \(path)\n")
          #expect(ended.errors == "")
        } else {
          #expect(ended.status == 1, "\(ended)")
          #expect(ended.output == "", "a refusal is on the standard error alone")
          #expect(ended.errors.hasPrefix("\(path) was not opened: "), "\(ended.errors)")
        }
      }
    }
  }

  @Test(
    arguments: [
      ([], "no word"), (["/no-such-folder/a.db", "--host"], "\"/no-such-folder/a.db\" \"--host\""),
      // Taken for a path, it would be in a folder that is not there, so that no file is left where the tests run
      (["--no-such-folder/a.db"], "\"--no-such-folder/a.db\""),
      ([""], "\"\""),
      // As an unset variable of a script gives it. The system would refuse it too, once the database was made
      (["/no-such-folder/a.db", ""], "\"/no-such-folder/a.db\" \"\""),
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
