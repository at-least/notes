import Deployment
import Foundation
import NotesStore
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

/// The worker that a script under test is given, by the name that its refusals give as the example.
private let worker = "worker1"
/// What the stand-in of `git` says HEAD is.
private let commit = "5f0e7c1d9a3b48265c7d0e1f2a3b4c5d6e7f8091"

/// What stands in for `systemctl` on a unit that runs `process`, whose last end had `status` and left it in `state`, and which
/// has the other two once it was stopped.
private func systemctl(
  process: String = "echo 0", status: String = "0", state: String = "inactive",
  statusAfterTheStop: String? = nil, stateAfterTheStop: String? = nil, stop: String = ":",
  start: String = ":"
) -> String {
  """
  after() { if [ -e "$HOME/stopped" ]; then echo "$2"; else echo "$1"; fi; }
  case "$1 $3" in
    'show MainPID') \(process) ;;
    'show ExecMainStatus') after '\(status)' '\(statusAfterTheStop ?? status)' ;;
    'show ActiveState') after '\(state)' '\(stateAfterTheStop ?? state)' ;;
    'stop ') echo >"$HOME/stopped"; \(stop) ;;
    'start ') \(start) ;;
  esac
  """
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
      var words = [worker]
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
          testDescription: "no worker is named", words: [], step: "prepare", status: 2,
          place: "not compared", says: "and was given 0: scripts/deploy.sh worker1"),
        DeployEnd(
          testDescription: "the worker is an empty word", words: [""], step: "prepare", status: 2,
          place: "not compared", says: "and was given 1: scripts/deploy.sh worker1"),
        DeployEnd(
          testDescription: "a word follows the worker", words: [worker, "now"], step: "prepare",
          status: 2, place: "not compared", says: "and was given 2: scripts/deploy.sh worker1"),
        DeployEnd(
          testDescription: "no folder can be made for the file",
          standIns: ["mktemp": "echo 'No space left on device' >&2; exit 1"],
          step: "prepare", status: 1, place: "not compared", says: "No space left on device"),
        DeployEnd(
          testDescription: "the worker has no file to give",
          standIns: ["one-gate": "echo 'no full run passed for this tree' >&2; exit 1"],
          step: "take", status: 1, place: "not compared", says: "no full run passed for this tree"),
        DeployEnd(
          testDescription: "the file that came is not the worker's",
          standIns: ["rsync": "printf other >\"$3\""],
          step: "take", status: 1, place: "not compared",
          says: "the file that came is not the one that worker1 gave"),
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
          testDescription: "the stop fails",
          standIns: ["systemctl": systemctl(stop: "echo 'Access denied' >&2; exit 4")],
          step: "stop", status: 4, place: "in place", says: "Access denied"),
        DeployEnd(
          testDescription: "the start fails",
          standIns: ["systemctl": systemctl(start: "echo 'Unit is masked' >&2; exit 1")],
          step: "start", status: 1, place: "in place",
          says:
            ", the file of COMMIT in place. The server was stopped, and no start of the new one is known to have gone well\n"
        ),
        DeployEnd(
          testDescription: "a signal comes in the start",
          standIns: ["systemctl": systemctl(start: "kill -TERM $PPID")],
          step: "start", status: 143, place: "in place",
          says: "deploy: failed at the step start with status 143 "),
        DeployEnd(
          testDescription: "the last server ended with the status of a refused database",
          standIns: ["systemctl": systemctl(status: "90", state: "failed")],
          step: "look", status: 1, place: "not in place",
          says:
            "links to. Then run: sudo systemctl reset-failed notes, and this again; the log of the unit's newest start:"
        ),
        DeployEnd(
          testDescription: "the last server ended so, and systemd is about to start it again",
          standIns: ["systemctl": systemctl(status: "90", state: "activating")],
          step: "look", status: 1, place: "not in place",
          says: "deploy: the unit's server ended last with the status 90, "),
        DeployEnd(
          testDescription: "the last server ended so, and a person has reset the unit since",
          standIns: ["systemctl": systemctl(status: "90", state: "inactive")],
          step: "commit", status: 0, place: "in place", says: "deploy: COMMIT is deployed, in "),
        DeployEnd(
          testDescription: "the last server ended in an error that may pass",
          standIns: ["systemctl": systemctl(status: "1", state: "failed")],
          step: "commit", status: 0, place: "in place", says: "deploy: COMMIT is deployed, in "),
        DeployEnd(
          testDescription: "how the last server ended is not told",
          standIns: ["systemctl": systemctl(status: "", state: "failed")],
          step: "look", status: 1, place: "not in place",
          says: "as systemctl show gave no status or no state. Nothing was installed. "),
        DeployEnd(
          testDescription: "the server ends with that status as it is stopped",
          standIns: [
            "systemctl": systemctl(statusAfterTheStop: "90", stateAfterTheStop: "failed")
          ],
          step: "stop", status: 1, place: "in place",
          says:
            ", the file of COMMIT in place. The old server is ended, and the new one was not started\n"
        ),
        DeployEnd(
          testDescription: "how the server ended as it was stopped is not told",
          standIns: ["systemctl": systemctl(statusAfterTheStop: "", stateAfterTheStop: "failed")],
          step: "stop", status: 1, place: "in place",
          says: ". The old server is ended, and the new one was not started\n"),
        DeployEnd(
          testDescription: "the new server is not to be ended",
          // It would be well by the second look, which nobody is to take
          standIns: [
            "curl":
              "[ -e \"$HOME/asked\" ] && printf 200 || { echo >\"$HOME/asked\"; printf 500; }"
          ],
          step: "health", status: 1, place: "in place",
          says:
            "deploy: the new server answered 500: its database is damaged or lost its files since the start. It alone may have the last saves: do not stop, "
        ),
        DeployEnd(
          testDescription: "another program answers at the port", standIns: ["curl": "printf 404"],
          step: "health", status: 1, place: "in place",
          says: "deploy: the server answered 404, and not 200; "),
        DeployEnd(
          testDescription: "the server listens at the third try",
          standIns: [
            "curl":
              "echo >>\"$HOME/tries\"; [ $(wc -l <\"$HOME/tries\") -ge 3 ] || exit 7; printf 200"
          ],
          step: "commit", status: 0, place: "in place", says: "deploy: COMMIT is deployed, in "),
        DeployEnd(
          testDescription: "the server found no database",
          standIns: [
            "curl": "echo 'curl: (7) Failed to connect' >&2; exit 7",
            "journalctl": "echo 'serve: no file is at `/srv`'",
          ],
          step: "health", status: 1, place: "in place", says: "\nserve: no file is at `/srv`"),
        DeployEnd(
          testDescription: "another commit's server started",
          standIns: ["journalctl": "echo 'epoch 9f listening on 127.0.0.1:8790, built from 0123'"],
          step: "commit", status: 1, place: "in place",
          says:
            "deploy: the start named another commit, or none; the log of the unit's newest start:"),
        DeployEnd(
          testDescription: "the start's line is not in the journal",
          standIns: ["journalctl": "echo 'No journal entry found' >&2; exit 1"],
          step: "commit", status: 1, place: "in place", says: "deploy: journalctl gave none"),
      ])
    func aDeployLeavesOneRowHoweverItEndsAndSaysEachStep(end: DeployEnd) async throws {
      let deploy = try await deployOfStandIns(
        [path(ofScript: "deploy.sh")] + end.words, standIns: end.standIns,
        isTheFirst: end.isTheFirst)
      let said = deploy.ended.output
      #expect(deploy.ended.status == end.status, "\(said)")
      let lines = said.split(separator: "\n")
      let steps = lines.compactMap { $0.firstMatch(of: #/^deploy: ([a-z]+): /#)?.1 }
      #expect(steps.last == end.step[...], "\(said)")
      #expect(
        Array(
          ["prepare", "take", "look", "install", "stop", "start", "health", "commit"].prefix(
            steps.count)) == steps, "\(said)")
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

    /// What a deploy meets where the unit runs a server, and what it says of it. What is not `isAllWell` ends it before it installs
    /// anything, and the server runs on.
    enum MetByADeploy: CaseIterable {
      case allIsWell, fileMoved, fileDeleted, fileReplaced, fileEmptied, logDeleted, logReplaced
      case sharedMemoryDeleted, systemctlFails, noNumber, aProcessThatCannotBeSeen
      case damageMetBefore, anotherFileSeenBefore, noAnswer

      /// What the server meets and says by a 500 before the deploy, while each file is at its path again by then, with its number
      /// and with bytes.
      func isMet(byTheServer client: Client, atItsDatabase path: String) async throws {
        let database = URL(fileURLWithPath: path)
        let away = path + ".away"
        switch self {
        case .damageMetBefore:
          let backup = try Data(contentsOf: database)
          try overwrite(database, with: Data("x".utf8))
          try #require(try await client.changes(since: 0).status == 500)
          try overwrite(database, with: backup)
        case .anotherFileSeenBefore:
          try FileManager.default.moveItem(atPath: path, toPath: away)
          try FileManager.default.copyItem(atPath: away, toPath: path)
          try #require(try await client.putKeyring(base: 0, blob: blobOf("k")).status == 500)
          try FileManager.default.removeItem(atPath: path)
          try FileManager.default.moveItem(atPath: away, toPath: path)
        default: try lost?.happens(toTheDatabaseAt: path)
        }
      }

      var lost: LostUnderTheServer? {
        switch self {
        case .fileMoved: .fileMoved
        case .fileDeleted: .fileDeleted
        case .fileReplaced: .fileReplaced
        case .fileEmptied: .fileEmptied
        case .logDeleted: .logDeleted
        case .logReplaced: .logReplaced
        case .sharedMemoryDeleted: .sharedMemoryDeleted
        case .allIsWell, .systemctlFails, .noNumber, .aProcessThatCannotBeSeen, .damageMetBefore,
          .anotherFileSeenBefore, .noAnswer:
          nil
        }
      }

      func says(of path: String) -> String {
        switch self {
        case .allIsWell: "has the three files at their paths open, the database of "
        case .fileMoved, .fileDeleted: "deploy: \(path) cannot be looked at, or is not there, "
        case .fileReplaced: "deploy: the file at \(path) is not one that the server, process "
        case .fileEmptied: "deploy: the file at \(path) is empty"
        case .logDeleted: "deploy: \(path)-wal cannot be looked at, or is not there, "
        case .logReplaced: "deploy: the file at \(path)-wal is not one that the server, process "
        case .sharedMemoryDeleted: "deploy: \(path)-shm cannot be looked at, or is not there, "
        case .systemctlFails: "cannot be told, as systemctl show failed"
        case .noNumber: "cannot be told, as systemctl show gave \"\" for its process"
        case .aProcessThatCannotBeSeen: " has open cannot be seen"
        case .damageMetBefore, .anotherFileSeenBefore: ", answered GET /healthz with 500, "
        case .noAnswer: ", did not answer GET /healthz, as curl says above. "
        }
      }

      /// What stands in for `systemctl show`, where the server's process is `process`.
      func shown(_ process: Int32) -> String {
        switch self {
        case .systemctlFails: "echo 'Failed to connect to bus' >&2; exit 1"
        case .noNumber: "echo"
        // Past the most that Linux gives a process, 2^22
        case .aProcessThatCannotBeSeen: "echo 4194305"
        default: "echo \(process)"
        }
      }
    }

    /// A restart ends the server, and with it all that is in a file which is not at its path any more. The server is a real one,
    /// whose files are looked at as the system has them; that of `stat` has the deployed database's path be this one's.
    @Test(arguments: MetByADeploy.allCases)
    func aDeployEndsNoServerThatAloneMayHaveTheLastSaves(met: MetByADeploy) async throws {
      let deployed = try #require(Words([])).database
      try await withTemporaryFolder { folder in
        let path = folder.appendingPathComponent("notes.db").path
        try await makeNewDatabase(at: path, log: silentLog)
        var process: Int32 = 0
        try await ServerProgram.run(database: path, started: { process = $0 }) { program in
          _ = try await program.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).versions()
          try await met.isMet(byTheServer: program.client, atItsDatabase: path)
          let port = try #require(program.client.baseURL.port)
          let deploy = try await deployOfStandIns(
            [self.path(ofScript: "deploy.sh"), worker],
            standIns: [
              "systemctl": systemctl(process: met.shown(process)),
              // The server's own port in place of the deployed one, or one where nothing listens
              "curl": """
              for word in "$@"; do last=$word; done
              exec /usr/bin/curl -sS --max-time 5 -o /dev/null -w '%{http_code}' \
                "$(echo "$last" | sed 's|:[0-9][0-9]*/|:\(met == .noAnswer ? 1 : port)/|')"
              """,
              "stat": """
              for word in "$@"; do
                shift
                case $word in \(deployed)*) word="\(path)${word#\(deployed)}" ;; esac
                set -- "$@" "$word"
              done
              exec /usr/bin/stat "$@"
              """,
            ])
          let said = deploy.ended.output
          #expect(said.contains(met.says(of: deployed)), "\(said)")
          #expect(!said.contains(" was asked for "), "\(said)")
          guard met != .allIsWell else {
            #expect(deploy.ended.status == 0, "\(said)")
            #expect(deploy.installed == "new")
            return
          }
          #expect(
            said.contains(
              "do not stop, restart or end it, and move nothing, before the steps of https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database are taken"
            ), "\(said)")
          #expect(deploy.ended.status == 1, "\(said)")
          #expect(deploy.row == [commit, "look", "1", "not in place"])
          #expect(deploy.installed == "old")
          #expect(deploy.programs == ["notes"])
        }
      }
    }

    /// As where the connection it was started over is lost, or its output is piped into a program that has read enough. The
    /// stand-in of `install` says that it was called and waits until the reader has closed the output, so the line of the
    /// step after it is the first that nobody can read, and one of the deploy's own, not of a script that it runs. The signs
    /// go by two pipes beside the output, which the outer shell holds open: no opening of one waits for its other end. The
    /// reader is given its sign at the script's end too, so a script that never calls `install` leaves nobody waiting.
    @Test func aDeployWhoseOutputNobodyReadsAnyMoreLeavesItsRow() async throws {
      let deploy = try await deployOfStandIns(
        [
          "/bin/sh", "-c",
          """
          cd "$HOME" && mkfifo called closed && exec 3<>called 4<>closed &&
            { "$0" "$1" 2>&1; echo >&3; } | { read -r _ <&3; exec <&-; echo >&4; }
          """,
          path(ofScript: "deploy.sh"), worker,
        ],
        standIns: [
          "install":
            "echo >\"$HOME/called\"; read -r _ <\"$HOME/closed\"; exec /usr/bin/install \"$@\""
        ])
      #expect(deploy.installed == "new")
      #expect(deploy.programs == ["notes"])
      #expect(deploy.leftInItsTemporaryFolder.isEmpty)
      #expect(deploy.row == [commit, "stop", "141", "in place"])
    }

    /// One way that the fetch of the file from a worker can end, by itself and not in a deploy.
    struct FetchEnd: Sendable, CustomTestStringConvertible {
      let testDescription: String
      var words = [worker, "."]
      var standIns: [String: String] = [:]
      let status: Int32
      let says: String
      /// Whether it ends before any other machine is asked for anything.
      var isBeforeTheWorker = false
    }

    /// `scripts/fetch-release.sh` with the same stand-ins, started in the folder that the file is to go into. Each refusal
    /// names what mends it, and none leaves a file there.
    @Test(
      arguments: [
        FetchEnd(
          testDescription: "all goes well", status: 0,
          says: "/notes is the file of COMMIT from worker1:"),
        FetchEnd(
          testDescription: "no worker is named", words: [], status: 2,
          says: "and was given 0: scripts/fetch-release.sh worker1 <folder>",
          isBeforeTheWorker: true),
        FetchEnd(
          testDescription: "the worker is an empty word", words: ["", "."], status: 2,
          says: "and was given 2: scripts/fetch-release.sh worker1 <folder>",
          isBeforeTheWorker: true),
        FetchEnd(
          testDescription: "no folder is named", words: [worker], status: 2,
          says: "and was given 1: scripts/fetch-release.sh worker1 <folder>",
          isBeforeTheWorker: true),
        FetchEnd(
          testDescription: "the folder is not there", words: [worker, "none"], status: 2,
          says: "none is no folder that the file can go into: make it, then run this again",
          isBeforeTheWorker: true),
        FetchEnd(
          testDescription: "the checkout holds what is not committed",
          standIns: [
            "git": "if [ \"$1\" = status ]; then echo '?? new.swift'; else echo \(commit); fi"
          ],
          status: 1,
          says:
            "holds what is not committed (git status --porcelain lists it), and the file is a commit's: commit it or put it away",
          isBeforeTheWorker: true),
        FetchEnd(
          testDescription: "the worker is not reached",
          standIns: ["on-worker": "echo 'on-worker: worker1 is not chosen' >&2; exit 255"],
          status: 1,
          says:
            "worker1 was not reached, or the connection to it broke, as on-worker says above: run this again once ssh worker1 is answered"
        ),
        FetchEnd(
          testDescription: "no run of the commit passed on the worker",
          standIns: ["one-gate": "echo 'no full run passed for this tree' >&2; exit 1"],
          status: 1,
          says:
            "passed there for COMMIT: on-worker --on worker1 one-gate test --all, then run this again"
        ),
        FetchEnd(
          testDescription: "on-worker refuses its words",
          standIns: ["on-worker": "echo 'on-worker: run it on boss' >&2; exit 2"], status: 1,
          says: "on-worker --on worker1 ended with 2, for what stands above"),
        FetchEnd(
          testDescription: "the worker gives no sum", standIns: ["on-worker": "echo done"],
          status: 1, says: "printed no line of sha256sum's"),
        FetchEnd(
          testDescription: "the copy breaks off",
          standIns: ["rsync": "echo 'rsync: connection unexpectedly closed' >&2; exit 12"],
          status: 1, says: "rsync did not bring worker1:"),
        FetchEnd(
          testDescription: "another file came", standIns: ["rsync": "printf other >\"$3\""],
          status: 1, says: "the file that came is not the one that worker1 gave, and is deleted"),
      ])
    func aFetchBringsTheWorkersFileOrSaysWhatMendsIt(end: FetchEnd) async throws {
      try await withStandIns(end.standIns) { places in
        let ended = try await ended(
          [
            "/bin/sh", "-c", "cd \"$TMPDIR\" && exec \"$0\" \"$@\"",
            path(ofScript: "fetch-release.sh"),
          ]
            + end.words, environment: places.environment)
        let said = ended.output
        #expect(ended.status == end.status, "\(said)")
        #expect(said.contains(end.says.replacing("COMMIT", with: commit)), "\(said)")
        #expect(!said.contains(" was asked for "), "\(said)")
        #expect(said.contains(" is asked of worker1") == !end.isBeforeTheWorker, "\(said)")
        #expect(
          said.split(separator: "\n").last?.hasPrefix("fetch-release: ") == true, "\(said)")
        let came = try FileManager.default.contentsOfDirectory(atPath: places.temporary.path)
        #expect(came == (end.status == 0 ? ["notes"] : []))
        guard end.status == 0 else { return }
        #expect(
          try String(
            contentsOf: places.temporary.appendingPathComponent("notes"), encoding: .utf8) == "new")
        // the sha256 of "new", by sha256sum
        let sum = "11507a0e2f5e69d5dfa40a62a1bd7b6ee57e6bcd85c67c9b8431b36fff21c437"
        #expect(said.contains("sha256 \(sum) there and \(sum) here"), "\(said)")
      }
    }

    /// The folder on the worker is emptied before the file is put into it, and that folder alone: the builds beside it are what
    /// the next run there builds on.
    @Test func aFetchEmptiesItsOwnFolderOnTheWorkerAlone() async throws {
      try await withStandIns([:]) { places in
        let build = places.worktree.appendingPathComponent("server/.build")
        let files = FileManager.default
        for folder in ["shipped", "debug"] {
          let made = build.appendingPathComponent(folder)
          try files.createDirectory(at: made, withIntermediateDirectories: true)
          try Data("before".utf8).write(to: made.appendingPathComponent("before"))
        }
        let ended = try await ended(
          [path(ofScript: "fetch-release.sh"), worker, places.temporary.path],
          environment: places.environment)
        #expect(ended.status == 0, "\(ended.output)")
        #expect(
          try files.contentsOfDirectory(atPath: build.appendingPathComponent("shipped").path)
            == ["server"])
        #expect(
          try files.contentsOfDirectory(atPath: build.appendingPathComponent("debug").path)
            == ["before"])
      }
    }

    private func path(ofScript name: String) -> String {
      repository.appendingPathComponent("scripts/\(name)").path
    }

    private func shippedFile() throws -> String {
      try #require(try Gate.step("release").ships?.files.first)
    }

    /// The words that a program which asks or changes the machine's own server may be given: another unit, another port or a
    /// start before the newest would have the deploy pass over a server that is not the one it installed. `sudo` starts what it
    /// is given, so a program named by its path would be the machine's own and no stand-in. `git` is given what the scripts
    /// ask of the checkout, whose files are not committed yet where a change of them is tested.
    private func wordsItMayBeGiven(_ program: String) throws -> [[String]]? {
      let ofTheNewestStart = ["--unit", "notes", "--invocation=0", "--output", "cat", "--no-pager"]
      switch program {
      case "git": return [["rev-parse", "HEAD"], ["status", "--porcelain"]]
      case "sudo": return [["systemctl", "stop", "notes"], ["systemctl", "start", "notes"]]
      case "systemctl":
        return [["stop", "notes"], ["start", "notes"]]
          + ["MainPID", "ExecMainStatus", "ActiveState"].map {
            ["show", "--property", $0, "--value", "notes"]
          }
      case "curl":
        let port = try #require(Words([])).port
        return [
          [
            "-sS", "--max-time", "5", "-o", "/dev/null", "-w", "%{http_code}",
            "http://\(listenHost):\(port)/healthz",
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
    /// the unit is root's to stop and to start, where it is `systemctl` and no `sudo` started it. Each word is compared on a line of its
    /// own, in brackets, which show where it ends. `on-worker` and `rsync` are given a path of the test's own, so they are held
    /// to the worker that was named, and `one-gate` to the worker: it is not run on this machine.
    private func refusalOfOtherWords(_ program: String) throws -> String? {
      switch program {
      case "on-worker":
        return
          "[ \"$1 $2\" = '--on \(worker)' ] || { echo \"on-worker was asked for $*\" >&2; exit 64; }"
      case "rsync":
        return
          "case \"$# $1 $2\" in '3 -a \(worker):/'*) ;; *) echo \"rsync was asked for $*\" >&2; exit 64 ;; esac"
      case "one-gate":
        return
          "[ \"${STARTED_BY_ON_WORKER-} $# $1\" = 'yes 2 shipped' ] || { echo \"one-gate was asked for $*\" >&2; exit 64; }"
      default: break
      }
      guard let allowed = try wordsItMayBeGiven(program) else { return nil }
      let patterns = allowed.map { "'\($0.map { "<\($0)>" }.joined(separator: "\n"))'" }
      let ofWords =
        "case \"$(printf '<%s>\\n' \"$@\")\" in \(patterns.joined(separator: "|"))) ;; *) echo \"\(program) was asked for $*\" >&2; exit 64 ;; esac"
      guard program == "systemctl" else { return ofWords }
      return ofWords
        + "\n[ \"$1\" = show ] || [ -n \"${STARTED_BY_SUDO-}\" ] || { echo 'systemctl was asked for with no sudo' >&2; exit 64; }"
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

    /// The folders of a run with stand-ins, and the environment in which it finds them first.
    private struct StandInPlaces {
      let programs: URL
      let home: URL
      let temporary: URL
      /// What stands in for the worktree that `on-worker` has on the worker.
      let worktree: URL

      var environment: [String: String] {
        [
          "PATH": "\(programs.path):/usr/bin:/bin", "HOME": home.path, "TMPDIR": temporary.path,
        ]
      }
    }

    /// Runs `test` where every program that the scripts call to ask or change a machine, this one or a worker, is a stand-in:
    /// those of a run where all goes well, and `standIns` in their place. That of `ssh` is called by none of them: it stands
    /// there so that a script which begins to call it reaches no machine.
    private func withStandIns(
      _ standIns: [String: String], _ test: (StandInPlaces) async throws -> Void
    ) async throws {
      let shipped = try shippedFile()
      try await withTemporaryFolder { folder in
        let places = StandInPlaces(
          programs: folder.appendingPathComponent("programs"),
          home: folder.appendingPathComponent("home"),
          temporary: folder.appendingPathComponent("temporary"),
          worktree: folder.appendingPathComponent("worktree"))
        let files = FileManager.default
        for made in [places.programs, places.home, places.temporary, places.worktree] {
          try files.createDirectory(at: made, withIntermediateDirectories: true)
        }
        let allGoesWell = [
          "git": "[ \"$1\" = status ] || echo \(commit)",
          "on-worker":
            "shift 2; cd '\(places.worktree.path)' && echo \"on-worker: $* began\" && STARTED_BY_ON_WORKER=yes exec \"$@\"",
          "one-gate":
            "mkdir -p \"$2/$(dirname \(shipped))\" && printf new >\"$2/\(shipped)\" && echo \"$2/\(shipped)\"",
          "rsync": "cp \"${2#*:}\" \"$3\"",
          "ssh": "echo \"ssh was asked for $*\" >&2; exit 64",
          "sudo": "STARTED_BY_SUDO=yes exec \"$@\"",
          // The unit runs no server, so there is no process whose files are looked at
          "systemctl": systemctl(),
          "stat": "echo \"stat was asked for $*\" >&2; exit 64",
          "curl": "printf 200",
          "journalctl": "echo 'epoch 9f listening on 127.0.0.1:8790, built from \(commit)'",
          "sleep": ":",
        ]
        for (name, body) in allGoesWell.merging(standIns, uniquingKeysWith: { $1 }) {
          let program = places.programs.appendingPathComponent(name)
          let lines = ["#!/bin/sh", try refusalOfOtherWords(name), body].compactMap { $0 }
          try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: program)
          try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        }
        try await test(places)
      }
    }

    /// Runs `command`, which is to run the deploy's script, where the file "old" is installed, or none where it `isTheFirst`,
    /// with `standIns` in place of those of a deploy where all goes well.
    private func deployOfStandIns(
      _ command: [String], standIns: [String: String], isTheFirst: Bool = false
    ) async throws -> StandInDeploy {
      var result: StandInDeploy?
      try await withStandIns(standIns) { places in
        let files = FileManager.default
        let bin = places.home.appendingPathComponent(".local/bin")
        let installed = bin.appendingPathComponent("notes")
        if !isTheFirst {
          try files.createDirectory(at: bin, withIntermediateDirectories: true)
          try Data("old".utf8).write(to: installed)
        }
        let ended = try await ended(command, environment: places.environment)
        let table = try String(
          contentsOf: places.home.appendingPathComponent(".local/state/notes/deploys.tsv"),
          encoding: .utf8)
        let rows = table.split(separator: "\n")
        try #require(rows.count == 1, "\(table)")
        let columns = rows[0].split(separator: "\t").map(String.init)
        try #require(columns.count == 5, "\(table)")
        result = StandInDeploy(
          ended: ended,
          installed: files.fileExists(atPath: installed.path)
            ? try String(contentsOf: installed, encoding: .utf8) : nil,
          programs: try files.contentsOfDirectory(atPath: bin.path),
          leftInItsTemporaryFolder: try files.contentsOfDirectory(atPath: places.temporary.path),
          time: columns[0], row: Array(columns.dropFirst()))
      }
      return try #require(result)
    }
  #endif
}
