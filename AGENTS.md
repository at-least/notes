# Notes

A Markdown note app for macOS and iOS with a small Swift server; agents write all of it. The design, the server
contract, the crypto and the build order are in PLAN.md. This file holds only what an agent needs in every
session and cannot read out of the code.

## Read first

- PLAN.md, "User decisions": settled. Do not reopen them in code or in questions.
- A change in behavior changes PLAN.md in the same commit: it is the brief the next agent builds from. A
  measured number goes in its "Assumptions" table, with its date.

## Gates

- `gate test`, OneGate's command, runs the gate, the package `Gate/`: on the mini the rules, the server's part and
  the app's; on lab the rules and the server's part, as the app builds on macOS alone. It runs every check, and the
  test steps that have not passed for the files they read: before each stage's commit. `gate test --all`, the whole
  suite, runs on GitHub's machines, Linux and macOS (`.github/workflows/gate.yml`): at each push to
  main, and by `gh workflow run gate` for a tip that failed for no fault of its own. On lab or the mini it runs once,
  before an app release, and no agent runs it there otherwise.
- `gate passed [<commit>]` says whether the commit has a full pass on both systems, and what is missing when it has not:
  a commit that has both is not gated again, and an app release asks it first. A run that failed leaves a note on its
  commit in `refs/notes/gate-failed`.
- A check that fails ends the gate at once; a failing test step is named and the other test steps run.
- A rule of this repository's own is in `Gate/Sources/NotesGate/Rules.swift`, with a fault planted for it in
  `Gate/Tests/NotesGateTests/RulesTests.swift`.
- The iOS UI tests take about 15 minutes on the mini; run nothing heavy beside them, as a UI test fails under load. The gate
  outlives a 10-minute background shell: `nohup gate test > gate.log 2>&1 &`, then wait for that process to end
  and read the log's last lines: a pass says so, and a failed run's last line names the check it stopped at or the
  steps that failed. What the iOS tests print is in a file the log names, which GitHub keeps for 14 days from a run
  that failed: `gh run download <run>`.
- `scripts/deploy.sh` is a deploy: run it only when the task is one.
- The repository is public, and so are its runs' logs, its notes and its commit messages: no address of a machine, mail
  address, key or person's data goes into any of them.

## Where a new test goes

- Acceptance: in through an entry point, the result read back through one. A test that names a table, a column
  or a private function is a unit test.
  - Swift: `app/NotesCore/Tests/NotesSyncAcceptanceTests/`. Alone: `cd app/NotesCore && swift test --filter
    NotesSyncAcceptanceTests`.
  - The server: `server/Tests/AcceptanceTests/`. Alone: `cd server && swift test --filter AcceptanceTests`.
  - The store's file from outside the store (an earlier build's file, a refused write): through OneDB, as the store
    does; no target imports the system's `SQLite3`.
  - The app: `app/UITests/NotesUITests.swift`, one source set for both platforms; the gate runs the iOS one.
    A test launches the app with `-uitest-temp-store <dir>`: the in-process fake server and a Keychain service
    of its own, never `notes.example.com` or the user's master key.
    `-uitest-password-set-up <password>` beside it has the app set that password up before it opens, by its own code
    (`app/Notes/UITestPasswordSetUp.swift`). A test begins so, with `launchWithPasswordSetUp()`, unless it is about the
    setup or its session must hold the password from its start, as after a relaunch none does.
- Out of the gate: `NOTES_E2E=1` runs `EndToEndTests` against a server built on lab over ssh (the rehearsal);
  the macOS UI tests (the reason is in `Gate/Sources/NotesGate/AppPart.swift`), run by hand on the mini:
  `xcodebuild -project app/Notes.xcodeproj -scheme Notes-macOS -destination platform=macOS test`. `command -v xcodebuild`
  is to say `~/bin/xcodebuild`, which comes before `/usr/bin` on the PATH: for a test on `platform=macOS` it waits until
  another project's macOS UI tests end, as two runs at once take each other's clicks on the one screen.
  `/usr/bin/xcodebuild` does not wait.

## Conventions

- Commit subject `<Area>: <sentence>`, Area one of App, NotesTests, NotesSync, NotesSyncTests, NotesCrypto, NotesAPI,
  NotesCore, UITests, Acceptance, Server, Gate, Docs.
- A comment says why, with a measured number's date. A comment that restates the code or PLAN.md or tells
  the history of a replaced design goes.
- Text the user reads lives in one place per side: `Message` in `app/Notes/AppModel.swift` for the app's
  screens, `SyncMessages` in `app/NotesCore/Sources/NotesSync/Status.swift` for sync's. A string PLAN.md quotes
  changes there too.

## Traps

- Driving the macOS app by hand: `open -n <built Notes.app> --args -uitest-temp-store /tmp/<dir>` runs it against
  the fake server; the binary launched directly dies under the sandbox. A build on the DerivedData volume
  sometimes needs `codesign -f -s -` on `Notes.debug.dylib` and on the app again before it launches.
- The mini's one screen is shared: another agent's run may hold the front. Check `frontmost` right before every
  keystroke. A `Notes` launch now and then comes up with no window (macOS 27.2 beta): relaunch.
