# Notes

A Markdown note app for macOS and iOS with a small Swift server; agents write all of it. The design, the server
contract, the crypto and the build order are in PLAN.md. This file holds only what an agent needs in every
session and cannot read out of the code.

## Read first

- PLAN.md, "User decisions": settled. Do not reopen them in code or in questions.
- A change in behavior changes PLAN.md in the same commit: it is the brief the next agent builds from. A
  measured number goes in its "Assumptions" table, with its date.

## Gates

- `scripts/gate.sh` is the gate: the whole suite, once, for every change ready. It runs `scripts/server-gate.sh`
  (8 s once built, a cold build takes minutes) and then `scripts/app-gate.sh` (about 40 min alone), on the mini.
  On lab `scripts/server-gate.sh` runs alone.
- A format, build or rule check that fails ends the gate at once. A test step that fails is named and the other test
  steps run; the last line names every step that failed, and nothing is recorded. A pass records the working copy's
  tree in `~/.cache/notes-gate/passes.tsv`, and `scripts/gate.sh passed` says whether a tree is there: a change whose
  tree is recorded is merged on that and not gated again.
- A builder working beside others runs `scripts/gate.sh --checks` and its own tests with their neighbours, writes
  how many ran in `Gate:`, and leaves the test steps to the gate. `scripts/gate-lib-test.sh` holds the gate's own
  behavior (`scripts/gate-lib.sh`).
- The gate outlives a 10-minute background shell: `nohup scripts/gate.sh > gate.log 2>&1 &`, then read the log
  for `gate: OK`.
- `scripts/deploy.sh` is a deploy: run it only when the task is one.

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
- Out of the gate: `NOTES_E2E=1` runs `EndToEndTests` against a server built on lab over ssh (the rehearsal);
  the macOS UI tests (the reason is in `scripts/app-gate.sh`).

## Conventions

- Commit subject `<Area>: <sentence>`, Area one of App, NotesTests, NotesSync, NotesSyncTests, NotesCrypto, NotesAPI,
  NotesCore, UITests, Acceptance, Server, Docs.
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
