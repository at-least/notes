# Notes

A Markdown note app for macOS and iOS with a small Swift server; agents write all of it. The design, the server
contract, the crypto and the build order are in PLAN.md. This file holds only what an agent needs in every
session and cannot read out of the code.

## Read first

- PLAN.md, "User decisions": settled. Do not reopen them in code or in questions.
- A change in behavior changes PLAN.md in the same commit: it is the brief the next agent builds from. A
  measured number goes in its "Assumptions" table, with its date.

## Gates

- `one-gate test` runs the gate that `one-gate.json` describes, before each stage's commit: OneGate's standard, every
  check, and the test steps whose `reads` hold a change. boss, where the checkouts are, builds, tests and gates nothing:
  a session there runs Linux's half as `on-worker one-gate test` (dotfiles `bin/on-worker`), on what the checkout holds.
  The app builds on macOS alone, so a change to it is gated there too ("On macOS", below).
- `one-gate test --all`, every step of the system it runs on, runs at a push to main on GitHub's machine for Linux
  (`.github/workflows/gate.yml`; `gh workflow run gate` runs it again for a tip that failed for no fault of its own), and
  by night on the user's own machines, by `fleet gates`. By hand it runs once, before an app release, for a commit of
  main: `fleet gate linux|macos notes <commit>`. A deploy has a run of its own, on the worker whose file it installs
  (PLAN.md, 2. Deploy).
- `one-gate passed [<commit>]` says whether the commit has a full pass on both systems, and what is missing when it has not:
  a commit that has both is not gated again but for a deploy, whose file only the worker that ran its gate keeps, and
  an app release asks `one-gate passed` first. A run that failed on GitHub leaves a note on its commit in
  `refs/notes/gate-failed`.
- A check that fails ends the gate at once; a failing test step is named and the other test steps run.
- A rule of this repository's own is a `refuse-lines` check of the part `rules` in `one-gate.json`. A new or changed one is
  tried before its commit: a line for each thing its pattern names is written into a file it reads, and
  `one-gate test rules` is to name every one. What the gate checks that no pattern says is a program in `checks/`, with
  its tests.
- A pass says so in the gate's last line, and a failed run's last line names the check it stopped at or the steps that
  failed. What a failed program printed is in the file the log names, on the machine that ran it, kept for some days
  with the run's `.xcresult`; a failed run on GitHub keeps it as an artifact: `gh run download <run>`.
- `scripts/deploy.sh` is a deploy: run it only when the task is one. Its tests,
  `server/Tests/AcceptanceTests/DeployScriptTests.swift`, have stand-ins of each program it calls that asks or changes the
  machine: one that it newly calls gets one there.
- `notes` with no word, and `notes make-new-database`, are the deployed server's, with its database and its port. By hand it
  is run on a database of its own, which `notes make-new-database --trial <database>` makes: `sleep 600 | notes --trial
  <database>`, as a trial stops once its standard input ends, which an agent's shell gives at once.
- The repository is public, and so are its runs' logs, its notes and its commit messages: no address of a machine, mail
  address, key or person's data goes into any of them.

## On macOS

What the mini alone can do. Each command is run in the checkout on boss, in the folder named, and `on-mini` (dotfiles
`bin/on-mini`) runs it on the mini on what the checkout holds, committed or not.

- The tests of what the Mac's code alone does, with no app and no window on the screen (`app/NotesMacTests`), which the
  gate's step `mac-unit` runs: `on-mini bash -c 'cd app && swift test'`, with `--filter <text>` for some of them.
- The app's half of the gate: `on-mini one-gate test`. The iOS UI tests in it take about 15 minutes; run nothing heavy
  on the mini beside them, as a UI test fails under load. The gate outlives a 10-minute background shell:
  `nohup on-mini one-gate test > gate.log 2>&1 &`, then wait for that process to end and read the log's last lines.
- The rehearsal, `EndToEndTests`: two devices against the checkout's server, which the test builds and starts over ssh
  on the machine that `NOTES_E2E` names, a worker. No gate runs it. In `app/NotesCore`:
  `on-mini env NOTES_E2E=worker1 swift test --filter twoDevicesSyncThroughAServerOnAnotherMachine`.
- The macOS UI tests, which no gate runs either, for what only the app on the screen shows (the menu, the windows'
  focus): a run takes the mini's one screen for about ten minutes and, at a test that fails over products on the
  external volume, where the gate builds, stands still at a question (below).
  `on-mini xcodebuild -project app/Notes.xcodeproj -scheme Notes-macOS -destination platform=macOS -derivedDataPath /private/tmp/notes-macos-ui-<run> test`,
  `<run>` a name of the run's own. The gate's check `project` makes `app/Notes.xcodeproj`, so a gate there comes first.
  - The derived data is on the internal disk. Xcode's own folder is on an external volume there, and at a test's first
    failure the test runner reads the object files in it: macOS asks on the screen whether the runner may, and the run
    stands still until the question is answered (2026-12-22). An agent does not press its buttons: it tells the user and
    waits.
  - The runner ends at each failed assertion and is started again, so the log's closing count is the last start's alone:
    `xcrun xcresulttool get test-results summary --path <the run's .xcresult>` on the mini counts them all.
  - `on-mini bash -c 'command -v xcodebuild'` is to say `~/bin/xcodebuild`: for a test on `platform=macOS` it waits until
    another project's macOS UI tests end, as two runs at once take each other's clicks on the one screen.
    `/usr/bin/xcodebuild` does not wait.

## Where a new test goes

- Acceptance: in through an entry point, the result read back through one. A test that names a table, a column
  or a private function is a unit test.
  - Swift: `app/NotesCore/Tests/NotesSyncAcceptanceTests/`. Alone: `cd app/NotesCore && swift test --filter
    NotesSyncAcceptanceTests`.
  - The server: `server/Tests/AcceptanceTests/`. Alone: `cd server && swift test --filter AcceptanceTests`.
  - The store's file from outside the store (an earlier build's file, a refused write): through OneSQLite, as the store
    does; no target imports the system's `SQLite3`.
  - The app: `app/UITests/NotesUITests.swift`, one source set for both platforms; the gate runs the iOS one.
    A test launches the app with `-uitest-temp-store <dir>`: the in-process fake server and a Keychain service
    of its own, never a real server or the user's master key.
    `-uitest-password-set-up <password>` beside it has the app set that password up before it opens, by its own code
    (`app/Notes/UITestPasswordSetUp.swift`). A test begins so, with `launchWithPasswordSetUp()`, unless it is about the
    setup or its session must hold the password from its start, as after a relaunch none does.
- Unit, of what the Mac's code alone does (`#if os(macOS)`: the editor, the quit, the menu's and the windows' parts):
  `app/NotesMacTests/`. `app/Package.swift` builds the app's sources for it with no app around them, and the tests run in a
  process of their own on the Mac of whoever is signed in, outside any simulator. So a test there reaches no Keychain, no
  store of the user's, no server, no general pasteboard and no screen: `app/Package.swift` leaves out the two files that
  do, and two rules of the gate refuse the rest, with what to write. A test begins with `NotesOnAMac()`, whose
  `screen()` is the app's own notes screen in a window that is never shown; a paste is read from a pasteboard of the
  test's own name. The next point's rules hold here too.
- Unit, of the app: `app/NotesTests/`. The tests run beside each other in one process and share its main actor, its log,
  its Keychain and the one window scene. The gate refuses a test that runs alone, is switched off or waits by a clock,
  and its refusal says what to write. What it cannot see:
  - A line of the log is looked for by what is the test's own in it, a note's id or a key's: every test's lines are in
    the log. A line that holds nothing of the kind is given it in the app, or the test asks another thing than the log.
    The system hands a line over late, so a test reads the log by `SystemLog` alone (`app/NotesTests/SystemLog.swift`),
    made before what the test asks about: `lines(with:where:)` waits for the line it looks for, `linesSoFar()` for all
    that was written before the call.
  - What a test names (a Keychain service, a file) has a UUID of the test's in its name or is in its `TemporaryFolder`,
    and nothing is kept in a static variable or in `UserDefaults`.
  - That a derivation or a sync is still at work is no fact a test can count on, unless the test holds it
    (`DerivationGate`, `TestTime`, `Line`).
  - While `derivations` is closed, a test awaits nothing of the model's plainly: an app that derives in it would leave the
    test hanging, not failing. It writes `waitUntil("the end of …") { model.actsLeft == 0 }` for the acts, and
    `waitUntilEnded` for a sync or another call (`app/NotesTests/Waiting.swift`).
  - `syncNow()` leaves an act behind it, which closes a copy whose row has moved: a test that then moves the row itself
    writes `await model.settled()` first.

## Conventions

- Commit subject `<Area>: <sentence>`, with one Area, which is one of these:
  - `App`: `app/Notes`, and `app/server-host.sh`, which its build runs.
  - `NotesTests`, `NotesMacTests`, `UITests`: the folder of `app/` of that name.
  - `NotesAPI`, `NotesCrypto`, `NotesSync`: the target of `app/NotesCore` of that name; `NotesCrypto` with its tests.
  - `NotesSyncTests`: that target, and `NotesSyncTestSupport`.
  - `NotesCore`: `NotesLog`, what several of that package's targets share a change of, and the manifests of the app's side
    (`app/NotesCore/Package.swift`, `app/Package.swift`, `app/project.yml`).
  - `Server`: `server/` but for `AcceptanceTests`, `scripts/` and `note-put-cases.json`.
  - `Acceptance`: both targets of acceptance tests, `server/Tests/AcceptanceTests` and
    `app/NotesCore/Tests/NotesSyncAcceptanceTests`.
  - `Gate`: `one-gate.json`, `one-gate.Dockerfile`, `checks/` and `.github/`.
  - `Docs`: PLAN.md, AGENTS.md and README.md.
- A commit that changes two areas has the one of the code whose behavior it changes: the tests and the texts that go with
  it do not count. Where it changes the behavior of two, it has the one that the other had to follow.
- A comment says why, with a measured number's date. A comment that restates the code or PLAN.md or tells
  the history of a replaced design goes.
- What the app tells the user has one place per side: the sentences that the model says are in `Message`
  (`app/Notes/AppModel.swift`), those that sync says in `SyncMessages`
  (`app/NotesCore/Sources/NotesSync/Status.swift`). A view's own words, as a button's, a title's and a prompt that is
  always the same, stand in the view. A string PLAN.md quotes changes there too.

## Traps

- Driving the macOS app by hand: `open -n <built Notes.app> --args -uitest-temp-store /tmp/<dir>` runs it against
  the fake server; the binary launched directly dies under the sandbox. A build on the DerivedData volume
  sometimes needs `codesign -f -s -` on `Notes.debug.dylib` and on the app again before it launches.
- A macOS UI test that sets a password up leaves the item `com.newlix.notesapp.<its store's folder>` in the login Keychain,
  as the test runner may not delete an item of the app's (errSecInvalidOwnerEdit).
  `security delete-generic-password -s <the item's name>` does.
- The mini's one screen is shared: another agent's run may hold the front. Check `frontmost` right before every
  keystroke. A `Notes` launch now and then comes up with no window (macOS 27.2 beta): relaunch.
