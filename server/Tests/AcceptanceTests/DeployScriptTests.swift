#if os(Linux)
  import Foundation
  import ServerTestSupport
  import Testing

  /// What `one-gate.json` says of the file that is deployed.
  private struct Gate: Decodable {
    struct Part: Decodable { let steps: [Step]? }
    struct Step: Decodable {
      struct Ships: Decodable { let files: [String] }
      let step: String
      let ships: Ships?
      let environment: [String: String]?
    }
    let parts: [Part]

    static func step(_ name: String) throws -> Step {
      let json = try Data(contentsOf: repository.appendingPathComponent("one-gate.json"))
      let steps = try JSONDecoder().decode(Gate.self, from: json).parts.flatMap { $0.steps ?? [] }
      return try #require(steps.first { $0.step == name }, "the step \(name) in one-gate.json")
    }
  }

  @Test(.timeLimit(.minutes(1))) func theFileThatIsShippedIsTheOneThatIsTested() throws {
    let tested = try #require(try Gate.step("release-tests").environment?["NOTES_PROGRAM"])
    #expect(try Gate.step("release").ships?.files == [tested])
  }

  /// One way a deploy can end: the stand-ins that are other than in a deploy where all goes well, and what is to come of it.
  struct DeployEnd: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var standIns: [String: String] = [:]
    let step: String
    let status: Int32
    let isInPlace: Bool
    let says: String
  }

  /// `scripts/deploy.sh` with stand-ins of all it calls that asks or changes the machine, first in its PATH, and a home of its
  /// own. It installs nothing and restarts nothing here.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      DeployEnd(
        testDescription: "all goes well", step: "commit", status: 0, isInPlace: true,
        says: "deploy: COMMIT is deployed, in "),
      DeployEnd(
        testDescription: "the gate gives no file",
        standIns: ["one-gate": "echo 'no full run passed for this tree' >&2; exit 1"],
        step: "take", status: 1, isInPlace: false, says: "no full run passed for this tree"),
      DeployEnd(
        testDescription: "the file cannot be copied",
        standIns: ["install": "echo 'No space left on device' >&2; exit 1"],
        step: "install", status: 1, isInPlace: false, says: "No space left on device"),
      DeployEnd(
        testDescription: "the restart fails",
        standIns: ["systemctl": "echo 'Unit notes.service not found.' >&2; exit 5"],
        step: "restart", status: 5, isInPlace: true, says: "Unit notes.service not found."),
      DeployEnd(
        testDescription: "a signal comes in the restart",
        standIns: ["systemctl": "kill -TERM $PPID"],
        step: "restart", status: 143, isInPlace: true,
        says: "deploy: failed at the step restart with status 143 "),
      DeployEnd(
        testDescription: "the server found no database",
        standIns: [
          "curl": "echo 'curl: (7) Failed to connect' >&2; exit 7",
          "journalctl": "echo 'serve: no database is at /srv'",
        ],
        step: "health", status: 1, isInPlace: true, says: "\nserve: no database is at /srv"),
      DeployEnd(
        testDescription: "another commit's server started",
        standIns: ["journalctl": "echo 'epoch 9f listening on 127.0.0.1:8790, built from 0123'"],
        step: "commit", status: 1, isInPlace: true,
        says: "deploy: the start named another commit, or none; the log of this start:"),
      DeployEnd(
        testDescription: "the start's line is not in the journal",
        standIns: ["journalctl": "echo 'No journal entry found' >&2; exit 1"],
        step: "commit", status: 1, isInPlace: true, says: "deploy: journalctl gave none"),
    ])
  func aDeployLeavesOneRowHoweverItEndsAndSaysEachStep(end: DeployEnd) async throws {
    let commit = try await output(of: "git", "-C", repository.path, "rev-parse", "HEAD")
    let shipped = try #require(try Gate.step("release").ships?.files.first)
    try await withTemporaryFolder { folder in
      let files = FileManager.default
      let programs = folder.appendingPathComponent("programs")
      let home = folder.appendingPathComponent("home")
      let temporary = folder.appendingPathComponent("temporary")
      let bin = home.appendingPathComponent(".local/bin")
      for made in [programs, bin, temporary] {
        try files.createDirectory(at: made, withIntermediateDirectories: true)
      }
      let installed = bin.appendingPathComponent("notes")
      try Data("old".utf8).write(to: installed)
      let allGoesWell = [
        "one-gate":
          "[ \"$1\" = shipped ] && mkdir -p \"$2/$(dirname \(shipped))\" && printf new >\"$2/\(shipped)\" && echo \"$2/\(shipped)\"",
        "sudo": "exec \"$@\"",
        "systemctl": "[ \"$*\" = 'restart notes' ]",
        "curl": "echo ok",
        "journalctl": "echo 'epoch 9f listening on 127.0.0.1:8790, built from \(commit)'",
        "sleep": ":",
      ]
      for (name, body) in allGoesWell.merging(end.standIns, uniquingKeysWith: { $1 }) {
        let program = programs.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: program)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
      }

      let deploy = try await ended(
        [repository.appendingPathComponent("scripts/deploy.sh").path],
        environment: [
          "PATH": "\(programs.path):/usr/bin:/bin", "HOME": home.path, "TMPDIR": temporary.path,
        ])

      #expect(deploy.status == end.status, "\(deploy.output)")
      let lines = deploy.output.split(separator: "\n")
      #expect(lines.first == "deploy: begins with \(commit)", "\(deploy.output)")
      let steps = lines.compactMap { $0.firstMatch(of: #/^deploy: ([a-z]+): /#)?.1 }
      #expect(steps.last == end.step[...], "\(deploy.output)")
      #expect(
        Array(["take", "install", "restart", "health", "commit"].prefix(steps.count)) == steps,
        "\(deploy.output)")
      #expect(
        deploy.output.contains(end.says.replacing("COMMIT", with: commit)), "\(deploy.output)")
      #expect(lines.last?.hasPrefix("deploy: ") == true, "\(deploy.output)")
      #expect(lines.last?.contains(/\b\d+s\b/) == true, "\(deploy.output)")
      #expect(try Data(contentsOf: installed) == Data((end.isInPlace ? "new" : "old").utf8))
      #expect(try files.contentsOfDirectory(atPath: temporary.path).isEmpty)

      let table = try String(
        contentsOf: home.appendingPathComponent(".local/state/notes/deploys.tsv"), encoding: .utf8)
      let rows = table.split(separator: "\n")
      try #require(rows.count == 1, "\(table)")
      let columns = rows[0].split(separator: "\t").map(String.init)
      try #require(columns.count == 5, "\(table)")
      #expect(columns[0].contains(/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/))
      #expect(
        Array(columns.dropFirst()) == [
          commit, end.step, "\(end.status)", end.isInPlace ? "in place" : "not in place",
        ])
    }
  }
#endif
