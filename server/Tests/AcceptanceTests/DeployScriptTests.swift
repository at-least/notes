import Deployment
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

extension ServerAcceptance {
  #if os(Linux)
    @Test func theFileThatIsShippedIsTheOneThatIsTested() throws {
      let tested = try #require(try Gate.step("release-tests").environment?["NOTES_PROGRAM"])
      #expect(try Gate.step("release").ships?.files == [tested])
    }

    /// One way a deploy can end: the stand-ins that are other than in a deploy where all goes well, and what is to come of it.
    struct DeployEnd: Sendable, CustomTestStringConvertible {
      let testDescription: String
      var standIns: [String: String] = [:]
      let step: String
      let status: Int32
      var isCommitKnown = true
      /// Whether no file was ever installed, nor the folder made that it goes into.
      var isTheFirst = false
      let place: String
      let says: String

      /// What the installed file holds by then, or nil where there is none.
      var installed: String? { place == "in place" ? "new" : isTheFirst ? nil : "old" }
    }

    /// `scripts/deploy.sh` with stand-ins of all it calls that asks or changes the machine, first in its PATH, and a home of its
    /// own. It installs nothing and restarts nothing here.
    @Test(
      arguments: [
        DeployEnd(
          testDescription: "all goes well", step: "commit", status: 0, place: "in place",
          says: "deploy: COMMIT is deployed, in "),
        DeployEnd(
          testDescription: "all goes well at the first deploy", step: "commit", status: 0,
          isTheFirst: true, place: "in place", says: "deploy: COMMIT is deployed, in "),
        DeployEnd(
          testDescription: "the file cannot be copied at the first deploy",
          standIns: ["install": "printf ne >\"$4\"; echo 'No space left on device' >&2; exit 1"],
          step: "install", status: 1, isTheFirst: true, place: "not in place",
          says: "No space left on device"),
        DeployEnd(
          testDescription: "git refuses the checkout",
          standIns: ["git": "echo 'fatal: detected dubious ownership' >&2; exit 128"],
          step: "prepare", status: 128, isCommitKnown: false, place: "not compared",
          says: "fatal: detected dubious ownership"),
        DeployEnd(
          testDescription: "no folder can be made for the file",
          standIns: ["mktemp": "echo 'No space left on device' >&2; exit 1"],
          step: "prepare", status: 1, place: "not compared", says: "No space left on device"),
        DeployEnd(
          testDescription: "the gate gives no file",
          standIns: ["one-gate": "echo 'no full run passed for this tree' >&2; exit 1"],
          step: "take", status: 1, place: "not compared", says: "no full run passed for this tree"),
        DeployEnd(
          testDescription: "the file cannot be copied",
          standIns: ["install": "printf ne >\"$4\"; echo 'No space left on device' >&2; exit 1"],
          step: "install", status: 1, place: "not in place", says: "No space left on device"),
        DeployEnd(
          testDescription: "a signal comes in the copy",
          standIns: ["install": "printf ne >\"$4\"; kill -TERM $PPID"],
          step: "install", status: 143, place: "not in place",
          says: "deploy: failed at the step install with status 143 "),
        DeployEnd(
          testDescription: "the copy cannot be renamed",
          standIns: ["mv": "echo 'Input/output error' >&2; exit 1"],
          step: "install", status: 1, place: "not in place", says: "Input/output error"),
        DeployEnd(
          testDescription: "the restart fails",
          standIns: ["systemctl": "echo 'Unit notes.service not found.' >&2; exit 5"],
          step: "restart", status: 5, place: "in place", says: "Unit notes.service not found."),
        DeployEnd(
          testDescription: "a signal comes in the restart",
          standIns: ["systemctl": "kill -TERM $PPID"],
          step: "restart", status: 143, place: "in place",
          says: "deploy: failed at the step restart with status 143 "),
        DeployEnd(
          testDescription: "the server found no database",
          standIns: [
            "curl": "echo 'curl: (7) Failed to connect' >&2; exit 7",
            "journalctl": "echo 'serve: no database is at /srv'",
          ],
          step: "health", status: 1, place: "in place", says: "\nserve: no database is at /srv"),
        DeployEnd(
          testDescription: "another commit's server started",
          standIns: ["journalctl": "echo 'epoch 9f listening on 127.0.0.1:8790, built from 0123'"],
          step: "commit", status: 1, place: "in place",
          says: "deploy: the start named another commit, or none; the log of this start:"),
        DeployEnd(
          testDescription: "the start's line is not in the journal",
          standIns: ["journalctl": "echo 'No journal entry found' >&2; exit 1"],
          step: "commit", status: 1, place: "in place", says: "deploy: journalctl gave none"),
      ])
    func aDeployLeavesOneRowHoweverItEndsAndSaysEachStep(end: DeployEnd) async throws {
      let commit = try await output(of: "git", "-C", repository.path, "rev-parse", "HEAD")
      let script = [repository.appendingPathComponent("scripts/deploy.sh").path]
      let deploy = try await deployOfStandIns(
        script, standIns: end.standIns, isTheFirst: end.isTheFirst, commit: commit)
      let said = deploy.ended.output
      #expect(deploy.ended.status == end.status, "\(said)")
      let lines = said.split(separator: "\n")
      let steps = lines.compactMap { $0.firstMatch(of: #/^deploy: ([a-z]+): /#)?.1 }
      #expect(steps.last == end.step[...], "\(said)")
      #expect(
        Array(["prepare", "take", "install", "restart", "health", "commit"].prefix(steps.count))
          == steps, "\(said)")
      #expect(said.contains(end.says.replacing("COMMIT", with: commit)), "\(said)")
      #expect(!said.contains(" was asked for "), "\(said)")
      #expect(lines.last?.hasPrefix("deploy: ") == true, "\(said)")
      #expect(lines.last?.contains(/\b\d+s\b/) == true, "\(said)")
      #expect(deploy.installed == end.installed)
      #expect(deploy.programs == (end.installed == nil ? [] : ["notes"]))
      #expect(deploy.leftInItsTemporaryFolder.isEmpty)
      #expect(deploy.time.contains(/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/))
      #expect(
        deploy.row == [
          end.isCommitKnown ? commit : "unknown", end.step, "\(end.status)", end.place,
        ])
    }

    /// As where the connection it was started over is lost, or its output is piped into a program that has read enough. The
    /// stand-in of `one-gate` says that it was called and waits until the reader has closed the output, so the line of the
    /// step after it is the first that nobody can read. The signs go by two pipes beside the output, which the outer shell
    /// holds open: no opening of one waits for its other end. The reader is given its sign at the script's end too, so a
    /// script that never calls `one-gate` leaves nobody waiting.
    @Test func aDeployWhoseOutputNobodyReadsAnyMoreLeavesItsRow() async throws {
      let commit = try await output(of: "git", "-C", repository.path, "rev-parse", "HEAD")
      let script = repository.appendingPathComponent("scripts/deploy.sh").path
      let deploy = try await deployOfStandIns(
        [
          "/bin/sh", "-c",
          """
          cd "$HOME" && mkfifo called closed && exec 3<>called 4<>closed &&
            { "$0" 2>&1; echo >&3; } | { read -r _ <&3; exec <&-; echo >&4; }
          """,
          script,
        ],
        standIns: [
          "one-gate":
            "echo >\"$HOME/called\"; read -r _ <\"$HOME/closed\"; \(shipsTheNewFile(at: try shippedFile()))"
        ], commit: commit)
      #expect(deploy.installed == "old")
      #expect(deploy.programs == ["notes"])
      #expect(deploy.leftInItsTemporaryFolder.isEmpty)
      #expect(deploy.row == [commit, "install", "141", "not in place"])
    }

    private func shippedFile() throws -> String {
      try #require(try Gate.step("release").ships?.files.first)
    }

    /// What a stand-in of `one-gate` runs to put a new file where `one-gate shipped` does.
    private func shipsTheNewFile(at path: String) -> String {
      "[ \"$1\" = shipped ] && mkdir -p \"$2/$(dirname \(path))\" && printf new >\"$2/\(path)\""
    }

    /// The words that a program which asks or changes the machine's own server may be given: another unit, another port or a
    /// start before the newest would have the deploy pass over a server that is not the one it installed. `sudo` starts what it
    /// is given, so a program named by its path would be the machine's own and no stand-in.
    private func wordsItMayBeGiven(_ program: String) throws -> [[String]]? {
      let ofTheNewestStart = ["--unit", "notes", "--invocation=0", "--output", "cat", "--no-pager"]
      switch program {
      case "sudo": return [["systemctl", "restart", "notes"]]
      case "systemctl": return [["restart", "notes"]]
      case "curl":
        let port = try #require(Words([])).port
        return [
          [
            "-fsS", "--max-time", "5", "--retry", "20", "--retry-connrefused", "--retry-delay", "1",
            "--retry-max-time", "20", "http://\(listenHost):\(port)/healthz",
          ]
        ]
      case "journalctl":
        return [
          ofTheNewestStart + ["--grep", "epoch [0-9a-f]+ listening on"],
          ofTheNewestStart + ["--lines", "20"],
        ]
      default: return nil
      }
    }

    /// The first lines of a stand-in of `program`, whatever it stands in for: they end it where it is given other words, or, as
    /// the unit is root's to restart, where it is `systemctl` and no `sudo` started it. Each word is compared on a line of its
    /// own, in brackets, which show where it ends.
    private func refusalOfOtherWords(_ program: String) throws -> String? {
      guard let allowed = try wordsItMayBeGiven(program) else { return nil }
      let patterns = allowed.map { "'\($0.map { "<\($0)>" }.joined(separator: "\n"))'" }
      let ofWords =
        "case \"$(printf '<%s>\\n' \"$@\")\" in \(patterns.joined(separator: "|"))) ;; *) echo \"\(program) was asked for $*\" >&2; exit 64 ;; esac"
      guard program == "systemctl" else { return ofWords }
      return ofWords
        + "\n[ -n \"${STARTED_BY_SUDO-}\" ] || { echo 'systemctl was asked for with no sudo' >&2; exit 64; }"
    }

    /// How a deploy with stand-ins ended, and what it left.
    private struct StandInDeploy {
      let ended: CommandEnded
      /// What the installed file holds, or nil where there is none.
      let installed: String?
      /// The files in its folder.
      let programs: [String]
      let leftInItsTemporaryFolder: [String]
      /// Of its one row: the time, and the columns after it.
      let time: String
      let row: [String]
    }

    /// Runs `command`, which is to run the deploy's script, where the file "old" is installed, or none where it `isTheFirst`,
    /// with `standIns` in place of those of a deploy where all goes well.
    private func deployOfStandIns(
      _ command: [String], standIns: [String: String], isTheFirst: Bool = false, commit: String
    ) async throws -> StandInDeploy {
      let shipped = try shippedFile()
      var result: StandInDeploy?
      try await withTemporaryFolder { folder in
        let files = FileManager.default
        let programs = folder.appendingPathComponent("programs")
        let home = folder.appendingPathComponent("home")
        let temporary = folder.appendingPathComponent("temporary")
        let bin = home.appendingPathComponent(".local/bin")
        for made in [programs, home, temporary] + (isTheFirst ? [] : [bin]) {
          try files.createDirectory(at: made, withIntermediateDirectories: true)
        }
        let installed = bin.appendingPathComponent("notes")
        if !isTheFirst { try Data("old".utf8).write(to: installed) }
        let allGoesWell = [
          "one-gate": "\(shipsTheNewFile(at: shipped)) && echo \"$2/\(shipped)\"",
          "sudo": "STARTED_BY_SUDO=yes exec \"$@\"",
          "systemctl": ":",
          "curl": "echo ok",
          "journalctl": "echo 'epoch 9f listening on 127.0.0.1:8790, built from \(commit)'",
          "sleep": ":",
        ]
        for (name, body) in allGoesWell.merging(standIns, uniquingKeysWith: { $1 }) {
          let program = programs.appendingPathComponent(name)
          let lines = ["#!/bin/sh", try refusalOfOtherWords(name), body].compactMap { $0 }
          try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: program)
          try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        }
        let ended = try await ended(
          command,
          environment: [
            "PATH": "\(programs.path):/usr/bin:/bin", "HOME": home.path, "TMPDIR": temporary.path,
          ])
        let table = try String(
          contentsOf: home.appendingPathComponent(".local/state/notes/deploys.tsv"), encoding: .utf8
        )
        let rows = table.split(separator: "\n")
        try #require(rows.count == 1, "\(table)")
        let columns = rows[0].split(separator: "\t").map(String.init)
        try #require(columns.count == 5, "\(table)")
        result = StandInDeploy(
          ended: ended,
          installed: files.fileExists(atPath: installed.path)
            ? try String(contentsOf: installed, encoding: .utf8) : nil,
          programs: try files.contentsOfDirectory(atPath: bin.path),
          leftInItsTemporaryFolder: try files.contentsOfDirectory(atPath: temporary.path),
          time: columns[0], row: Array(columns.dropFirst()))
      }
      return try #require(result)
    }
  #endif
}
