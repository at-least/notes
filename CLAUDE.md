# Notes

A Markdown note app for macOS and iOS with a small Go server; agents write all of it. The design, the server
contract, the crypto and the build order are in PLAN.md. This file holds only what an agent needs in every
session and cannot read out of the code.

## Read first

- PLAN.md, "User decisions": settled. Do not reopen them in code or in questions.
- A change in behavior changes PLAN.md in the same commit: it is the brief the next agent builds from. A
  measured number goes in its "Assumptions" table, with its date.

## Gates

Global CLAUDE.md, "Commits and pushes": a stage commits once its gate passes.

| Part | Machine | Command | Runs |
|---|---|---|---|
| `app/` (Swift) | the mini | `scripts/app-gate.sh` | swift-format lint, `swift test` in NotesCore, xcodegen, the macOS build, this checkout's simulator build and its UI tests; about 12 min |
| `server/` (Go) | lab | `scripts/server-gate.sh` in a checkout there | golangci-lint, then the unit suite and the acceptance suite (`-tags acc`), each alone |

- The app gate outlives a 10-minute background shell: `nohup scripts/app-gate.sh > gate.log 2>&1 &`, then read
  the log for `app gate: OK`.
- No lab checkout at hand: `rsync -a --delete server/ lab:/tmp/notes-<id>/` and run the gate in that directory
  (`EndToEndTests.swift` does the same).
- Format alone: `scripts/swift-format.sh lint app` (`format` rewrites).
- `scripts/deploy.sh` on lab rebuilds `~/go/bin/notes` and restarts `notes.service`: a deploy, run only when the
  task is one.

## Where a new test goes

- Acceptance: in through an entry point, the result read back through one. A test that names a table, a column
  or a private function is a unit test.
  - Swift: `app/NotesCore/Tests/NotesSyncAcceptanceTests/`; the gate rejects `@testable` and `import SQLite3`
    there. Alone: `cd app/NotesCore && swift test --filter NotesSyncAcceptanceTests`.
  - Go: `server/acceptance_test.go` (build tag `acc`, HTTP only; the gate rejects `openStore` and `store.` in
    it). Fixtures shared with the unit tests live in `server/testing_test.go`.
  - The app: `app/UITests/NotesUITests.swift`, one source set for both platforms; the gate runs the iOS one.
    A test launches the app with `-uitest-temp-store <dir>`: the in-process fake server and a Keychain service
    of its own, never `notes.example.com` or the user's master key.
- Unit: `NotesSyncTests`, `NotesCryptoTests`, `server/server_test.go`, `app/NotesTests`: the app's decisions
  called with values alone, and `AppModelTests`, the model over a store of its own with the server faked in
  process and the store's refusals made by a second connection's triggers.
- A test of anything that stores data writes a real database of its own (a SQLite file per test); a decision
  given values is tested with no storage.
- Out of the gate: `NOTES_E2E=1` runs `EndToEndTests` against a server built on lab over ssh (the rehearsal);
  the macOS UI tests (the reason is in `scripts/app-gate.sh`).

## Conventions

- Commit subject `<Area>: <sentence>`, Area one of App, NotesSync, NotesSyncTests, NotesCrypto, NotesAPI,
  NotesCore, UITests, Acceptance, Server.
- A comment says why, with a measured number's date. A comment that restates the code or PLAN.md or tells
  the history of a replaced design goes. Who decided is held by a test named for the behavior; both gates
  refuse a dated record of one.
- The one deployment's values are constants in code, not flags or settings: the server's listen address and
  database path, the app's server URL.
- Text the user reads lives in one place per side: `Message` in `app/Notes/AppModel.swift` for the app's
  screens, `SyncMessages` in `app/NotesCore/Sources/NotesSync/Status.swift` for sync's. A string PLAN.md quotes
  changes there too.

## Traps

- Driving the macOS app by hand: `open -n <built Notes.app> --args -uitest-temp-store /tmp/<dir>` runs it against
  the fake server; the binary launched directly dies under the sandbox. A build on the DerivedData volume
  sometimes needs `codesign -f -s -` on `Notes.debug.dylib` and on the app again before it launches.
- The mini's one screen is shared: another agent's run may hold the front. Check `frontmost` right before every
  keystroke. A `Notes` launch now and then comes up with no window (macOS 27.2 beta): relaunch.
