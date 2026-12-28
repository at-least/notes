# Notes: architecture and implementation plan

A Markdown note app for one person (the user), native on macOS and iOS, readable and writable offline, end-to-end
encrypted, synced through a small Swift server on boss. This file is the implementer's brief: build it stage by stage,
in order, and commit at the end of each stage with its gate in the `Gate:` trailer (global CLAUDE.md, "Commits and
pushes").

## User decisions

These are settled; do not reopen them in code or in questions.

- One user only. No accounts, no sharing.
- Native SwiftUI apps for macOS and iOS. No web client, no Android.
- No iCloud of any kind (iCloud Drive, CloudKit, iCloud Keychain).
- Offline reading and offline writing on every device.
- End-to-end encryption: boss, the NAS and offsite backups hold only ciphertext.
- The password can be changed.
- A single note can be locked with the account password (Crypto, Locked note).
- Locking a note requires the tailnet: the password is verified against the server's keyring before
  sealing, because with no recovery code, sealing under a stale password would be unrecoverable. Offline devices can
  read and edit but not lock.

## Assumptions

| Assumption | Status |
|---|---|
| Total notes fit on every device (thousands, text only) | guessed |
| No images or attachments in v1 | guessed |
| Every client is on the user's tailnet when it syncs | stated by user (Tailscale-only access), measured: the server and the iPhone are on it |
| CryptoKit has no password-based KDF in the iOS 27.2 SDK | measured: no `pbkdf`/`argon` symbol in `CryptoKit.swiftinterface` |
| CommonCrypto has PBKDF2-HMAC-SHA256 | measured: `CCKeyDerivationPBKDF`, `kCCPRFHmacAlgSHA256` in `CommonKeyDerivation.h` |
| OWASP: PBKDF2-HMAC-SHA256 at 600,000 iterations or more | measured: Password Storage Cheat Sheet line 14 |
| notes is not installed on boss: the owner had it removed on 2026-12-14 (unit, binary, Caddy site, and the dataset `/srv/db`). The last copy of the database is on the NAS, `/vault/db/notes/notes.db`, no longer pulled. Nothing of it is carried over, nor any account or app's store of before: notes starts over, every device gets the new app fresh, and that copy is the owner's to delete | told 2026-12-14, the starting over 2026-12-23 |
| A hung connection, on which nothing comes or goes, holds the editor and the forms for at most `longestIdle` of `URLSessionNotesAPI`, 20 s, and longer by the time that what the request sends takes on the slowest line served, 56 kbit/s, as the session sees nothing go while a piece of up to 2 MiB does. One on which something trickles holds them until `longestRequest` there, 30 minutes, which the largest put and its answer have time in on the slowest line served. Both are bounds of one request. A sync makes many, one for each page and for each note that it sends, and has no bound of its own: it goes on for as long as each of them ends in time, and the first that does not ends it in silence, as a lost connection does | the bounds are set in the app's own `URLSession` and held by tests; that 20 s are short enough is guessed 2026-12-05 |
| Undo's target on iPhone is 44 pt: a footnote's word alone is a tap of about 30 by 15 pt | measured 2026-12-06 |
| Opening the lock sheet with its field focused as the sheet began to slide in, the keyboard's change of field included, holds the main thread for 209 ms at the median of 74 openings and 290 ms at most. A key derivation takes 62 to 80 ms, off the main thread; on it, a Keychain read takes 12 ms at most and the seal of a keystroke 0.02 ms | measured 2026-12-16 on an iPhone 17 Pro simulator of the mini, iOS 27.2; no iPhone was measured |
| In a UI test `waitForExistence`, `waitForNonExistence` and an expectation with a predicate each take 1.02 to 1.10 s on a condition that is true already; `exists` takes 0.013 s | measured 2026-12-17 on an iPhone 17 Pro simulator of the mini, iOS 27.2 |
| One PUT whose body had one name of U+0301 and U+0316 in turn took the server 0.3 s with 64 KiB of them, 1.8 s with 128 KiB and more than 12 s with 256 KiB, the square of the length; a name of U+0301 alone, marks in their order, 0.17 s with 4,000 KiB, and one of ASCII 0.02 s | measured 2026-12-24 on Linux, a release build of Swift 6.4.3, before such a body was refused undecoded |
| A PUT of a body of 4 MiB took the server some 26 ms in a release build, of which 3 ms were the look for bytes that are no ASCII, and 1.3 s in a debug build, nearly all of it that look | measured 2026-12-24 on Linux, Swift 6.4.3 |
| The server's memory at its peak was 448 MiB as a client walked 93 MiB of notes in one page of at most 500 rows, and 62 MiB with a page's bytes bounded as well | measured 2026-12-24 on Linux, a debug build of Swift 6.4.3 |
| A save of a 2 KB note took the server 1.30 ms at the median of 4,000 with the look at the database's files in it, and 1.22 ms without, 4,000 of each in turns; `GET /healthz` 0.085 ms with the look and 0.065 ms without | measured 2026-12-26 on a worker, ext4, release builds of Swift 6.4.3, one client on one connection, at a load of 33 to 50 on 24 cores. With the look of each second beside it, and each write refused once there was trouble, two such runs gave 1.07 and 0.85 ms for a save, against 1.01 and 0.82 ms without the two, and 0.12 and 0.14 ms for `GET /healthz` with them and without, at a load of 31 to 45 |
| OneSQLite looks once more as it lets a database go whose close it refused, and may write the log into the file then: in 14 of 30 where a lost file was back by then, in 25 of 30 where the look of the close alone had failed, in 0 of 30 where a call had met damage | measured 2026-12-28 for OneSQLite 0.31.2 on the mini; so the server holds such a database until its process ends (`WatchedDatabase.close`) |
| Emptying the store's log takes 0.13 ms after one write of a 2 KB note, 4 ms with 975 pages in the log | measured 2026-12-22 for OneSQLite 0.16.0 on the mini; no iPhone was measured |
| The app's longest read of its store, the one of all notes, takes some 7 ms with 1,000 notes of 2 KB and 40 ms with 10,000 | measured 2026-12-27 for OneSQLite 0.29.0 on the mini, a debug build; no iPhone was measured |
| An app in the iOS simulator may hold 2,560 files open. The app's 402 unit tests, all begun at once with a store each, reached that: a read of the fake server's file failed with "Too many open files" and ended the app with every test in it. A store holds 11 files open | measured 2026-12-24 on an iPhone 17 Pro simulator of the mini, iOS 27.2 |

## Architecture

```
 iPhone app ─┐  local SQLite: plaintext, Data Protection       boss
             │                                    ┌──────────────────────────────────────────┐
             ├── HTTPS, tailnet only ────────────>│ caddy (native) notes.example.com         │
 Mac app ────┘  NotesCore: crypto, store, sync    │   └─> 127.0.0.1:8790 notes.service       │
                                                  │         └─> /srv/db/notes/notes.db (ciphertext)│
                                                  └──────────────────────────────────────────┘
                                                        │ hourly: zrepl snapshot, NAS pull
                                                        ▼
                                                  NAS (snapshots)

Not installed (since 2026-12-14, on the owner's word): the unit, the binary, the Caddy site and the dataset are gone
from boss, and the NAS no longer pulls the database. What becomes of its last copy is in Assumptions. The design above is
what an install builds again, by the numbered steps in Stages, 2. Deploy, and in their order.
```

- The server stores opaque blobs plus the metadata it serves: id, versions, deleted, updated_at, and two numbers of its
  own that no response carries: `seq`, for ordering and paging, and `save_number`, of a note's last save (Schema).
  It never sees a key or plaintext, so it has no auth of its own: the tailnet is its boundary, the same as ferry in the
  Caddyfile.
- Each client keeps every note locally in plaintext, in its app container (iOS Data Protection; FileVault on the
  Mac). Search runs locally. Encryption happens at the network boundary in `NotesCore`.
- A conflict is a save whose maker had not seen what stands on the server, which the versions it was made from tell
  (Server contract, Versions), and is resolved on the client by keeping both texts. Rejected: one number for a version,
  as a database that went back gives the same numbers again to other texts. Rejected too: CRDTs
  (Automerge, Yjs). One user rarely conflicts, and a CRDT ties the stored format to a library.

## Repository layout

One repo, kept on boss, where nothing of it is built or tested: a worker runs Linux's half of the gate on what boss's
checkout holds, the mini macOS's half (AGENTS.md, "Gates" and "On macOS"). On the mini the gate runs every part (the app
builds and tests on macOS alone), on a worker and on GitHub's machine the rules and the server's part.

```
README.md               the one file for people; opens by saying agents write the project
PLAN.md                 this file
server/                 Swift package `notes-server`, built and tested on the mini and on a worker
  Package.swift         OneSQLite, Hummingbird 2's HTTP server without its framework (HummingbirdCore) and what
                        NotesHTTP takes of its base (swift-nio, swift-http-types), swift-log, swift-service-lifecycle;
                        every dependency at an exact version
  Sources/NotesStore/   Store.swift: the schema and the queries, over OneSQLite, withStore, which opens the store of a
                        database that is there and closes it, and makeNewDatabase, which alone makes one;
                        WatchedDatabase.swift: the store's one way to its database, by which each write ends with the
                        look at the files, and the end that does not close it; EndStatus.swift: which errors end a program
                        with the status after which its unit does not start it again; Epoch.swift:
                        the form of an epoch, and how one is made; SavedVersions.swift: what a version is, and when one
                        covers another
  Sources/NotesHTTP/    Server.swift: the routes, their answers, one log line per request, and listen(_:), which
                        serves until stopped; Run.swift: one start of a program, from its database's opening to its
                        close, with the lines the log says of it
  Sources/notes/        the deployed executable
  Sources/Deployment/   Words.swift: constants for its listen address and database path, and its words, which `usage` says;
                        a library, so that the tests ask it what words come to before they start the executable
  Sources/RehearsalServer/
                        notes-rehearsal, the server at a port the system picks on a database it is given, which it makes
                        where none is: the app's end-to-end test starts it, which no gate runs; `usage` in main.swift
                        says its words
  Sources/CBuild/       the revision a release binary was built from, which it says when it starts
  Tests/AcceptanceTests/
                        the contract's tests, over HTTP alone; Support.swift holds the harness and the fixtures,
                        ServerProgram.swift runs the programs, for what only a process of its own shows
  Tests/NotesStoreTests/
                        the store's unit tests
  Tests/DeploymentTests/
                        the unit tests of the deployed executable's words
  Tests/ServerTestSupport/
                        the temporary folder a test is given, removed once the test ends, the store it is given,
                        closed then, and the log whose lines it reads
note-put-cases.json     what a put of a note answers, case by case (Server contract, Endpoints)
one-gate.json           the gate, which `one-gate test` runs: its parts, and the rules of this repository's own
one-gate.Dockerfile     the system and the packages Linux's whole gate runs on
checks/                 Swift package of what the gate runs that one-gate.json cannot say
  Sources/release-builds/
                        refuses a Release build of the app that holds what only a UI test is to reach, or that is
                        built without its server's host
  Sources/test-plan/    refuses a test plan of the iOS app that would not run each test once and as it is to, or that
                        names a target that is not the project's or is no test target of iOS, and a project or a scheme
                        that has a test the plan does not run
.github/workflows/gate.yml
                        when GitHub's machine runs Linux's whole gate, by OneGate's workflow
scripts/build-release.sh
                        the release binary that is deployed, as the gate builds it to test it
scripts/fetch-release.sh
                        run on boss: bring that very file from the worker whose gate built and tested it
scripts/deploy.sh       run on boss: install it as ~/.local/bin/notes, stop and start notes.service, record how it ended
app/
  project.yml           xcodegen; one app target per platform (Notes on macOS, Notes_iOS on iOS), a
                        UI-test bundle per platform and the iOS unit-test bundle (NotesTests_iOS)
  Notes-iOS.xctestplan  the test plan of the iOS scheme: which test targets it runs and how, and the unit tests' app's
                        launch argument
  server-host.sh        both apps' first build phase: ends a build that was given no server's host
  Notes/                SwiftUI sources; FakeServerAPI (the server contract in process) and UITestHooks
                        exist for the UI tests, UITestPasswordSetUp sets a password up for
                        those not about the setup, DebugLaunch tells a test's launch from a person's
  NotesTests/           unit tests of the app's decisions and of the model over a store of its own, run beside each
                        other in one process, in the iPhone's app
  Package.swift         the Mac app's code with no app around it, for the tests in NotesMacTests alone: it holds neither
                        the app's entry nor the system's Keychain calls (SystemKeychain.swift)
  NotesMacTests/        unit tests of what the Mac's code alone does, run by `swift test` with no window on the screen
  UITests/              XCUITests, one source set shared by both platforms
  NotesCore/            Swift package: NotesLog (what a log's line takes, and what no log shows of a value),
                        NotesCrypto, NotesAPI, NotesSync (LocalStore and Sync stay in one target); no UI, and one
                        dependency, OneSQLite. Test targets: NotesSyncAcceptanceTests (entry points only),
                        NotesSyncTests, NotesCryptoTests, and NotesSyncTestSupport,
                        which holds the fake server (FakeNotesAPI). What either fake answers with is one value,
                        ServerStandIn, compiled into the test support and into both apps' Debug builds
```

## Server contract

JSON over HTTPS at `https://notes.example.com`, which stands in this file for the real host (App, "Server host"). Blobs
are standard base64 (the JSON default of `Data` on both sides). `deleted` is a JSON bool. Ids are lowercase UUIDs
created by clients (`UUID().uuidString.lowercased()`), sent as made: the local store's one insert of a new note (create,
conflict copy, pulled row) refuses an id with a capital (`NoteIDNotLowercase`), so the id in a blob's authenticated data
is the one on the wire. An id not matching `^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$` is 400
`{"error":"id must be a lowercase UUID"}`, and the app's fake server refuses it the same way. Every request body is at
most `maxBodyBytes` of Server.swift, 4 MiB, a number that the app has too (`mostBytesOfABody` in URLSessionNotesAPI.swift)
and a test of the app's holds to it; larger is 413, and the rest of it is read before the connection's next request, so
that caddy may keep the connection.

A request body is JSON in ASCII, as every text the contract has in one is: each byte is from 0x01 to 0x7F, and no
character is written as a `\u` escape, in a name or a value the contract does not know either. Any other body is 400, with
words that name the place. The server looks at the bytes before it decodes them, as Swift brings a text to one Unicode
form to hash or compare it, which takes the square of the length of a run of combining marks (Assumptions). A byte 0x00
is refused with the rest because a decoder takes a body that has them for UTF-16, in which a mark may have no byte past
0x7F. `\/`, which the app's encoder writes for the slash of base64, is taken.

The server closes a connection on which nothing came for its longest idle time while no answer was owed, a body that
stopped half way included. An answer has the same time to be taken whole, counted from where the server has it ready:
past it the answer is cut, though its client is still reading. So the time is long enough for the largest answer, one
note's, over the slowest line that is served. Only where a later request that came whole waits on the same connection is
no answer cut before a stop. The server has a bounded number of connections at once; one past them is not refused, but
waits until another is closed. A stop closes a connection on which no answer is owed, cuts an answer that is not taken
whole yet, and has a longest time of its own for the requests that are still being read or answered, whose connections
it then closes: a client that was cut asks again. A save that still waits by then, for
another save or for a lock that another process holds, is not made, and one that has the lock runs to its end, made whole
or not at all; neither client gets an answer. The bounds stand in `ConnectionBounds.served`
(Server.swift) with their reasons, and a test holds them to those.

The server listens on `127.0.0.1:8790` (caddy is the only client) and opens `/srv/db/notes/notes.db`, the one
deployment's values as constants. Asked with no word, `notes` serves; `notes make-new-database` makes the database and
ends; any other word but `--trial` is refused, so that nobody starts the deployed server by asking for something else.
`--trial <database>` is for a test of the very file that is deployed: it takes the place of both values at once, so that no
trial reaches the deployed database or its port by leaving one out, and as a word it is seen in the call. The
program reaches the two by its words alone, which the compiler and a rule of the gate hold (Words.swift says which holds
what), and the tests' harness starts no `notes` whose words come to either, nor any program whose words hold the deployed
database's path (`refusalToStart`, ServerProgram.swift).
At each start under its unit the journal also holds one line from the Swift runtime, `Failed to set thread priority for
worker thread`: its cooperative thread pool may not raise a thread's priority in a service without `CAP_SYS_NICE`.
Nothing to act on (measured 2026-12-13 on boss: a program that only awaits prints it too, under a system unit and a
user one, and not from a shell; `LimitNICE`, `Nice` and `CPUWeight` change nothing, `AmbientCapabilities=CAP_SYS_NICE`
alone removes it, a capability the service has no other use for).

### Versions

An **epoch** is one start of the server: at process start it makes `epoch`, 16 random bytes as hex. A database that went
back in time (a restore, an empty one) is served only after a start. So what is saved from then on is saved under an
epoch no earlier version has, and an epoch other than the one that a client stored with its last page tells it that seqs
may have gone backwards.

The epoch also says which look at the server a request rests on. The server may be stopped between two requests of one
sender and started on another database, an empty one or another install's, as by a wrong mount, and no request fails
meanwhile. So the answer to the keyring's `GET` names the epoch, and each put carries that of the keyring answer its
sender acted on: one with another start's is refused (Endpoints), and nothing is written into a database that its sender
did not look at. The number of a keyring cannot say it, as two databases may each have one of the same number. A restart
on the same database is refused alike, as the server cannot tell the two apart, and costs the sender one more look.

A saved version's name is its epoch and its number. `versions` says what a content was made from: for each epoch the
highest number, `{"9f…": 4, "c1…": 7}`. It is known as a version vector, its actors being the server's starts and not the
devices.

- a **covers** b when for each epoch of b, a has the same or a higher number. In one epoch a note's saves are one chain,
  each made by a device that had seen the one before, so the highest number stands for all below it.
- A save says what it was made from, `base`. One that covers the row's `versions` was made by a device that had seen
  what stands there. Two versions of which neither covers the other are two texts made apart, and their numbers say
  nothing of which is newer.
- `versions` gains an entry at each start of the server under which the note is saved, some 40 bytes, and never loses
  one: without an entry of the row's, a save whose maker had not seen that text would cover the row and replace it.

### Schema

```sql
CREATE TABLE notes (
  id          TEXT PRIMARY KEY,
  save_number INTEGER NOT NULL CHECK (save_number >= 1),
                                        -- the number of the note's last save: it rises at each accepted put, and is the
                                        -- key of revisions. After an ordinary save it is the number versions has under
                                        -- that save's epoch; after one with same_as_base, which leaves versions as
                                        -- base, it belongs to none of them, though it may be equal to one
  versions    TEXT NOT NULL,            -- the JSON object, its keys sorted
  seq         INTEGER NOT NULL UNIQUE,  -- global change counter; max(seq)+1 inside the write transaction
  deleted     INTEGER NOT NULL CHECK (deleted IN (0, 1)),
  blob        BLOB CHECK (length(blob) > 0),
  updated_at  INTEGER NOT NULL,         -- unix ms, server clock
  CHECK ((blob IS NULL) = (deleted = 1))
) STRICT;
CREATE TABLE revisions (                -- append-only; write-only in v1, read by hand with sqlite3 after a look at the
                                        -- file (Records, "Note writes"; a revision is put back by a PUT, below). Kept
                                        -- because hourly snapshots miss edits made within the hour.
  note_id     TEXT NOT NULL,
  save_number INTEGER NOT NULL CHECK (save_number >= 1),
  deleted     INTEGER NOT NULL CHECK (deleted IN (0, 1)),
  blob        BLOB CHECK (length(blob) > 0),
  created_at  INTEGER NOT NULL,
  PRIMARY KEY (note_id, save_number),
  CHECK ((blob IS NULL) = (deleted = 1))
) STRICT;
CREATE TABLE keyring (
  id         INTEGER PRIMARY KEY CHECK (id = 1),
  version    INTEGER NOT NULL CHECK (version >= 1),
  blob       BLOB NOT NULL CHECK (length(blob) > 0)
) STRICT;
```

The file is stamped `PRAGMA user_version = 1`. A start opens a file so stamped as it stands, and refuses any other: the
server then does not start, its line in the journal says what to do, and it ends with a status of its own, after which
systemd does not start it again (Deploy, step 3).
- What OneSQLite does not open: no file, an empty one, a log (`-wal`) without its database, a file that is no database, one
  that lost its log or its `-shm` while it was opened. The line has OneSQLite's words whole, which name the files and the
  section of its README whose steps save the rows, as those of a lost database may be in its log, or in a program that has
  it open still, alone. For no file and an empty one alone the server adds what a new database is made by, and that it is
  made only where none ever was, or where the steps linked, taken to their end, say to make a new, empty one.
- A database with nothing in it, which OneSQLite opens and the server refuses.

  An empty database made in the place of any of these would answer as a healthy server does, and a password set up there
  would make a new master key, under which what is typed from then on opens beside none of the notes. So a new database is
  made by `notes make-new-database` alone, its tables and its stamp in one transaction, and only where nothing is.
- One of another form. No table and no row in it is changed (OneSQLite puts it in WAL mode as it opens it, and folds its
  `-wal` into it as it closes it, unless another process has the file open or the start is stopped before). With
  anything in its schema and no stamp it is as a database from before this server, which is moved away, with the files
  beside it, only where no database of this server was ever at the path and no program has it open, and by the steps that
  the line links to in every other case; with another stamp it is of a form this server does not read.

A revision is restored through the server and never written into `notes` by hand: a `PUT` of its blob with the row's
`versions` as `base`, `{}` where the note has no row, `same_as_base` false, which makes it a new version, and the
`epoch` of a `GET /v1/keyring` whose keyring has the `keyID` (Crypto) of the master key this blob is sealed under. A
blob written under the versions that stand there would be a second text of one name, and the devices that hold the first
would see nothing new and write over it. The put replaces the text that stands, whichever is newer: which text of a
database that was replaced is to come back is said in Deploy, "A database that goes back".

Through OneSQLite, the app's store's package: one writer and four readers, each on a thread of its own, WAL, foreign
keys enforced, every commit synced, and a ten-second wait for a lock another process holds. Writes run one at a time, so
`max(seq)+1` cannot race. Each write is one `BEGIN IMMEDIATE` transaction that is never cancelled by its client leaving
(Hummingbird cancels no request whose client went away, and a test holds it): it is committed or rolled back whole. A
commit SQLite refuses answers 500 and is rolled back, so the next write succeeds. The last thing in each write is OneSQLite's
look at the database's files (`tx.lostFiles()`): where one is not at its path any more, or the database's own is empty, the
write is rolled back and answers 500, so that a device keeps the note as not sent. The server takes the same look each second,
for as long as it has the database open. Once a look has found a file lost, or a call has met a damaged file, every write is
refused so until the server ends, also where each file is at its path again. OneSQLite keeps what a call has met
(`db.damageMet`), also where the call caught the error, or ended well all the same. What the server does then, and what the
looks do not see, is in Deploy, "A database that goes back".

### Endpoints

`GET /healthz` → 200 `ok`, or 500 where the server is not to be ended: one of its database's files is lost by a look at them
now, or was by one before, or a call has met a damaged file. It asks the system about the three files, and reads no row.

The paths begin with `/v1`, which names the form of the wire. While no server of a form is installed, that form may
change under its own path; Deploy says whether one is. While one is, a change gets paths of its own, `/v2/…` after
`/v1/…`, and those before it go: an app of the other form then reads a 404, which no path of its own form answers, and
says that the versions differ. That is why a keyring not set up is no 404 (below). The app from before this server asks
under `/v1` too, so no 404 stops it: Deploy says what does.

A note row in responses is `{"id","versions","deleted","blob","updated_at"}`; a deleted one has `"blob": null`.
Responses carry no `seq`: the server keeps the global `seq` column internally as its change counter and the paging
anchor, and the client's resume point comes from `next`. The client reads every answer from the server itself: its
session keeps no response cache, no cookies and no credentials.

The client takes no more of an answer than the largest right one has (`mostBytesOfAnAnswer` in URLSessionNotesAPI.swift,
which says how it is reckoned): what comes past it is refused as it comes, and the reading stopped. A note's `id`, an
`epoch` and each name in `versions` are looked at byte by byte, for their length and their form, before anything puts them
in a set or a dictionary or compares them (`WireForm`), and as a decoder of JSON hashes each name before any code of the
client sees it, the bytes that are no ASCII are written out before the body is decoded. Such an answer is a bad response,
whose line in the log names the field and the beginning of what it held, or the bound and what came.

`GET /v1/changes?since=<seq>`: `since` is required, from 0 to 9223372036854775807 in digits alone, with no sign and none
of them percent-encoded, else 400 with words that name what was sent, as it was sent. There is no `limit` parameter. → 200
`{"epoch", "notes":[row…] ordered by seq, "next":<seq of last row, or since>, "more":<bool>}`.
A page ends at a number of rows or at a number of bytes, whichever comes first (`mostRowsOfAPage` and `mostBytesOfAPage`
in Store.swift), and has at least one row where any is left, so that a reader always gets on. `more` is true when the page
ended at one of the two bounds, and the page after it may be empty.

`PUT /v1/notes/{id}` body
`{"epoch":<epoch>, "base":{…}, "same_as_base":<bool>, "deleted":<bool>, "blob":<base64 or null>}`
- Every field is required: a missing one is 400 and never a create, and a body `null` is 400.
- `epoch` is that of the keyring answer the sender acted on (Versions). One that has not the form of an epoch, 1 to 32
  characters of a-z and 0-9, is 400, and one that is not this start's is 412: nothing is written.
- `base` is an object of epochs, each 1 to 32 characters of a-z and 0-9, and numbers from 1, `{}` for a note never
  uploaded; anything else is 400.
- `same_as_base` says that the content is the very version `base` names, put back because the server lost it. With an
  empty `base` or with `deleted` true it is 400.
- `blob` is null exactly when `deleted` is true; anything else is 400, an empty blob included: a living note's blob is
  never empty, so an empty one is a client's fault.
- Accepted when there is no row, or `base` covers the row's `versions`. The number is one more than the row's
  `save_number` (0 with no row) or than the number `base` has in this epoch, whichever is larger. The row's `versions`
  becomes `base` with this epoch at that number, or `base` alone where `same_as_base` is true: a version put back keeps
  its name, so a device that holds it, or has typed on from it, sees nothing new. The row gets a new `seq` and
  `revisions` a row, all in one transaction; 200 `{"versions": {…}}`. Where no 64-bit number is left it is 400, which
  only a base the server never gave can bring about.
- Otherwise 409 `{"current": row}`: there is always a row.

The refusals of this put and of the keyring's have one order. First the 413 and each 400 that the request alone shows,
whatever its epoch; then the 412; and only then what the rows say: the 409, and a 400 that hangs on them (no number left,
a `base_version` above 0 where no keyring is). So nobody is told of the rows of a database that they did not look at.

What a put answers is held case by case by `note-put-cases.json` at the repository's root, whose `about` says how a case
reads. Whoever reads JSON, as the server's tests do, runs both its lists whole, `cases` and `bodies`; whoever takes
values, as a stand-in for the server in a test does, runs `cases` whole.

`GET /v1/keyring` → 200 `{"epoch", "keyring": {"version","blob"}}`, or 200 `{"epoch", "keyring": null}` before the first
setup. No 404, as a 404 is then only a server that does not know the path.
`PUT /v1/keyring` body `{"epoch","base_version","blob"}`, all required, a missing one 400; `epoch` is as in a note's
put. The keyring keeps its number: the put is accepted when `base_version` equals the stored version (0 = create); 200
`{}` or 409 `{}`: the client reads the status alone, and the next `GET` gives the version. `base_version > 0` while the
keyring row is missing is 400, not a 409: a change of the password reads the keyring first, and says that a server with
none does not have the notes (Flows). An empty `blob` is 400.

Every error the server's routes and handlers answer (400, 404, 405, 412, 413, 500) has the body `{"error": "<message>"}`;
a 409 carries its own body above. A store failure is 500 with the operation's name alone (`"write note"`); its cause and
the step that failed go to the log. A request whose head HTTP cannot parse never reaches them, nor does one whose target
and headers' names and values are over 80 KiB together or that has more than 1,000 headers: the web framework answers it
a 400 with no body, and no line is logged. The server reads a body in a `PUT` of a note or of the keyring alone: one
that cannot be read there, as where a chunk's size is no number, is the server's own 400, with its message and its log
line. After the answer to any other request with such a body the framework's 400 with no body follows on the connection.

Any other path is a 404, and any other method on one of the paths a 405. Their message says what was asked for, and a
405's the methods the path takes, which `Allow` names too. A long path and a long `since` are named in an answer and in
the log by their start and their length. A `HEAD` is answered as the `GET` of its path, without the body: it is
taken wherever GET is, and neither the message nor `Allow` names it.

### What a restore takes back

A database that went back holds what its copy held, until the devices sync:
- a text saved since the copy comes back from a device that holds it;
- a note deleted since the copy comes back, as no device holds what says it was deleted;
- the account's password is the copy's, while notes locked or moved to a newer password since keep that one.

## Crypto (NotesCrypto)

```
password ──PBKDF2──> wrapping key ──AES-GCM──> master key (random 256-bit, fixed) ──AES-GCM──> each note
```

- **Note blob**: byte `0x01` (format version) followed by `AES.GCM.SealedBox.combined` (nonce, ciphertext, tag).
  Plaintext is the note's Markdown text in UTF-8; the title is its first non-empty line read without its Markdown
  markers, `Note.title(of:)` in NotesSync.
  Authenticated data: `"notes/v1/note/" + id`, so the server cannot move a blob to another note.
- **Locked note** (a per-note lock, unlocked with the account password — the same single secret, no recovery), sealed
  twice. On the device (`LockedNote`, the store's column `blob`): a format byte, a 16-byte salt, the iteration count as
  a big-endian UInt32, a combined AES-GCM box holding the note's own random 256-bit key under the password
  (authenticated data `"notes/v1/locked/key"`), then a combined box of the note text under that key (authenticated data
  `"notes/v1/locked/text"`). The format byte is `0x03` for a locked note and `0x04` for a locked conflict copy (below).
  On the wire: byte `0x02`, then those bytes sealed under the master key as a text's are, with the authenticated data
  `"notes/v1/locked-note/" + id`. So the server can no more change a locked note or move it to another note than it can
  a text. The id stands in this seal alone, so the bytes on a device open in a copy of the note too. A blob that does
  not open under the master key ends the sync as a text's does, and so does one that opens to no byte, which holds no
  note. Two seals of one content differ, so contents are compared once opened.
- **A locked note of a form this build does not know**, whose first byte inside that seal is neither `0x03` nor `0x04`,
  is a newer build's. It ends no sync: it is kept as it came, byte for byte, and stands in the list as a locked note
  does. Its password does not open it here, and its detail says what App says of a blob in such a format. Nothing seals
  or rewrites it: a password change leaves it and names it (Change Password), its conflict copy has the same bytes, as
  its first byte says how the others are read, and what is typed into a note whose row holds one by then goes into a
  copy (Editing). It can be deleted, and the delete undone. A pull does not leave it waiting, so nothing of it goes up,
  but for the same bytes: where the server lost them in a restore, and after the undo of a delete, which leaves any note
  waiting.
- The master key does not open a locked note's text: a device holding the Keychain key is still locked out, which is the
  point. Change Password re-wraps every locked note that opens under the current
  password: each is an open under the current password and a seal under the new one, two KDFs (the seal hands back
  the key it drew, so an open copy adopts it and costs the seal's one). A note's key carries its wrap header (the bytes
  between the format byte and the text's box) and the format byte, so sealing an edit under it is one call with no KDF
  per keystroke, and the edit of a conflict copy stays one. An open
  session copy records the stored blob it is current with, read again after the open's derivation: a pull that moved
  the row meanwhile leaves no copy, and the open, with the typed password or the session's, tries the new blob once
  more (a row that moved again says "Notes couldn't unlock the note. Try again."); a row the store will
  not give up, as the open begins or again after the derivation, is refused as "Notes couldn't unlock the note.
  Try again.", and the Unlock under it tries again. Once a sync has ended, and the edits typed by then are written, each
  open copy whose row holds another blob than the copy is of, or no blob, is closed, by a read of the row and a look at
  the copy that no write of this device's comes between: selected, the note opens by itself again. What is typed over a
  blob that the row no longer holds is said in Editing.
- **A locked conflict copy** is a new note that holds the bytes another device locked, with the format byte `0x04`: no
  password is needed to make it, and it opens with the one those bytes were locked with. One function makes it
  (`LockedNote.asConflictCopy`). An edit of it, a re-wrap and a copy of it stay copies, and the list and its locked
  state name it "Locked Conflicted Copy" where another reads "Locked Note". What this costs: no device can read whether
  two locked blobs hold one text, so where one device changed the password while another had an unsent edit of a locked
  note, a copy is made though the edit was made from that same text; the note then opens with the old password, until it
  is opened and moved, and its copy with the new one.
- **A moved row is never overwritten.** A re-wrap under another password (`rewrapLockedBlobs`: a change's commit, its
  settle, a left note's move) writes against the blob it read, all in one transaction when there are several, and
  answers the rows it took; it edits nothing, so the row keeps its edit date and its place in the list. An edit of an
  open locked note (`writeEdit`) says which blob it was typed over, and where the row holds another one, that one stays
  in a copy (Editing). The blob is what tells the app that a row moved. An open copy, and what is typed over it, go on
  under the new password only where they are of the very blob the re-wrap replaced (`Session.adopt`).
- **The seal of a plain note is one transaction on the text the row holds** (`sealPlainNote`): the lock verifies the
  password against the keyring and makes the note's key first (the two KDFs, neither needing the text), then the store
  reads the row and writes its text sealed under that key. A pull or a keystroke that lands while the KDFs run is the
  text sealed, never overwritten by an older one; a row that is deleted or gone by then takes nothing, and one that
  another device locked stays as it is: the copy of what was typed into it here is sealed in its place (Editing). A lock
  still working as its session ends seals nothing, whenever its KDFs end: the seal is written only while the session
  that verified the password still stands.
- **Keyring blob** (JSON; opaque to the server):
  `{"format":1, "keyID", "kdf":"pbkdf2-sha256", "iterations":600000, "salt", "sealed"}`.
  `keyID` is the hex of the first 8 bytes of SHA-256 over `"notes/v1/key-id"` followed by the master key; it lets a
  device tell that its Keychain key is not the current one without trying to decrypt a note.
  `sealed` is the combined AES-GCM box of the master key's 32 bytes; salt is 16 random bytes; authenticated
  data `"notes/v1/keyring/password"`. Unwrapping reads `iterations` from the blob,
  so a later raise needs no format change. A form that this build does not read is refused before the KDF runs, as
  `unsupportedBlobFormat`, which says what was found and what is read: any other `format` or `kdf`, a blob that does not
  decode or is far longer than a keyring is, and, of a locked note as of the keyring, a count of rounds below 1 or far above
  this build's own (`mostIterationsRead`). A damaged count would else hold a processor for up to ten minutes at each try,
  and nothing ends a derivation. A raise past that bound would be refused by every build made before it.
- **A password's form**: its key is derived from its UTF-8 in Unicode's normal form C, for the keyring and for a locked
  note alike, taken in one place (`bytes(ofPassword:)`), as keyboards give an accent as one character or as two and a
  paste brings either. It is nothing but the form: a space, a capital or a full-width letter counts as it was typed. The
  form can never change, nor which characters it joins: there is no recovery, so a keyring or a locked note made before
  would open under no password. Unicode promises that of each character it has assigned. The system's tables are what joins
  them, and a character that they do not know yet, as one of a script added since, could get another key by an update.
  Swift's `==` takes the same passwords for one, so the app compares them so.
- **KDF**: PBKDF2-HMAC-SHA256 via `CCKeyDerivationPBKDF`, 600,000 iterations, 32-byte output. Rejected: Argon2id
  (OWASP's first choice) needs a vendored C library; PBKDF2 at the OWASP figure needs none. No minimum password
  length: the only rule is non-empty, because an empty password
  leaves the notes effectively unencrypted. A short password weakens the offline brute-force resistance the KDF
  provides; that trade is the user's to make.
- **No recovery code**: the master key is sealed under the password alone. A
  forgotten password means the notes stay encrypted; every copy of the keyring blob, in backups included, is
  equally unreadable. Rejected: keeping a recovery wrap — two secrets to record outweighs one recovery path.
- **Keychain**: the master key's 32 bytes under the service `com.newlix.notesapp`,
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, `kSecAttrSynchronizable` false. A key that replaces another is an
  update of the item, which names the key alone: the accessibility is the one the add gave. On the iPhone the two
  attributes keep the key on this device: it is in no iCloud Keychain, and a backup restored on another device has no
  readable one. On the Mac they do not reach as far: an app signed for no team has the login keychain, a file, where
  Apple says that an accessibility is not supported. What holds there is that the item is not synchronizable, so it
  never goes to iCloud Keychain, and that the keychain file is sealed under the login password; a copy of that file, a
  backup's too, carries the item.

### Flows

- **Setup screen**: `GET /v1/keyring`. `"keyring": null` → first device; a keyring → another device; anything else →
  the no-connection screen, the short label "Can't Reach the Server" over "Connect to your tailnet. Notes will keep
  trying." (the screen retries itself every 5 s); the same failure on a form says "Notes can't reach the server. Connect
  to your tailnet and try again." Both say so of a certificate not to trust too, as the server was not asked; a sync says
  that it is the certificate (Push).
- **A server of another form**: a 404, on whichever path, says that the server does not know what this app asks
  (Endpoints), and is never read as a server out of reach or as one with no keyring. The no-connection screen then says
  "The server and this app are of different versions." under "Can't Use the Server", and so does each form that asked
  the server; a sync ends with "Notes couldn't sync. The server and this app are of different versions. Update the older
  one." (red). The Keychain's key and the notes stay as they are.
- **First device**: password once → generate master key and the wrap → read the keyring, as the screen can stand for days
  → `PUT /v1/keyring` base 0, with the `epoch` of that read → store the master key in the Keychain. On 412 the server was
  started between the two, and both are done once more; a second 412 says "Notes couldn't set your password. Try
  again.". A read that fails is said on the form as a put that fails is. Where one of these reads finds a keyring, or the
  put is a 409, the server has a password by now, another device's or this one's own by a put whose answer was lost:
  re-read it — present, the typed password is tried as the unlock password against it; absent or read-failed, the server
  check routes the screen again.
- **Another device**: password → unwrap → Keychain.
- A Keychain write that fails keeps the key in memory for the process instead of crashing: the
  key is the right one (setup made it, or the keyring verified the password), so this process syncs on. A read
  takes that key before any item. The next launch asks for the password again, or, where the key was to replace another
  (a server without this device's notes, below), comes up with that one: a key replaces the one before it in one step,
  so a write that was refused leaves its item.
- **Change Password**: the current password, then the new password once — one form shape whatever the session holds: the
  typed current password is the change's source, never the session's own → unwrap the master key with the current one
  (wrong → "That password is incorrect. Try again.", nothing sent, the session's password kept: the typo refused the
  typed one alone; a keyring that does not parse → "The server's password record is damaged. Notes can't sync, lock,
  unlock or change a password until it is repaired.") → a new keyring blob, its salt and its sealed box made anew →
  re-wrap every locked row the store holds that opens under the current password, in memory (nothing sent until every
  one is re-wrapped; a failed KDF or store read ends the change with nothing sent) → read the keyring once more, as the
  server may have opened another database meanwhile (another keyring by then ends the change as one that a refused PUT finds,
  one without this device's notes as below) → `PUT /v1/keyring` with the version and the `epoch` of that read → commit the
  re-wrapped blobs in one transaction. After a 412, as the server was started between the two, and after a 409 that read
  is made again, and what stands decides:
  - the very blob that was sent: the change is made, and goes on as after a 200. The refusal answers one transmission of
    the PUT, and the system may have sent it before by itself, where a connection broke once the server had taken it;
  - the keyring the change was made of: it is put over once more. Where it still stands after a second refusal, the change
    ends with "Notes couldn't change the password. Try again.";
  - another one of this device's key: "Your password was changed on another device. Enter that password to continue.",
    the session's password dropped, and nothing of the notes changed;
  - none, or one of another key: as below;
  - a read that fails is said on the form as any read is, with the session's password kept, as nothing says yet whose
    change came first.

  A Lock press that the keyring refused while the PUT was out has said that it couldn't lock, and
  its line takes that sentence. The prompt of an open that it refused meanwhile takes it too, by the open's own look at
  the keyring, which waits for this answer; a prompt that stood before the change stands as it is, as its note has
  another password of its own. Other devices are unaffected: they hold the master key. A forgotten password has no path
  back; the keyring can only be replaced by wiping the notes (out of v1).
  - No keyring on the server, or one of another key: the change changes nothing, its form says the sentence of a server
    without the notes (below), and a sync starts at once, whose attention line has the way out. A lock does the same,
    with the sentence under its note or in the lock sheet. The `keyID` is looked at before any password is tried on a
    keyring: another account's may open under the same password, and its refusal says nothing of this one's.
  - The keyring PUT comes before the local commit: with the commit first, a sync in the window would
    push re-wrapped blobs no keyring opens, lost on every other device; PUT first, the worst case is local.
  - A PUT whose answer was lost is settled by one read: a server without the notes ends the change as above; a keyring
    that opens under the new password took it (one KDF, that path alone); otherwise nothing landed.
  - A commit that throws leaves the keyring on the new password and this device's locked notes on the old one — the one
    state a transaction's throw can leave. The change is finished all the same and the form closes; the commit is kept
    and retried with no KDF and no network at each sync trigger (an app that becomes active included) before the sync
    runs, and a change pressed meanwhile retries it first (still refused, that change sends nothing and its form says
    the sentence below); a change pressed while that retry and its settle are running waits for them to end, then runs
    on what they left, so a note still on the oldest password is moved by the retry and one sentence names what is
    left. Until it lands or the session ends (a key gone from the Keychain, a relaunch), the attention line (Status)
    says "Notes changed the password on the server, but couldn't update the locked notes on this device. They still open
    with your old password. Notes will keep trying."
  - A locked row that changed or arrived while the change ran, and one that did not open under the current password
    (sealed under a third one, or in a format this build does not read), is settled after the commit: opened under the
    current password and sealed under the new one (two KDFs), committed with its own compare-and-swap. Which these are,
    the commit's own transaction answers by their ids, and once those are done the settle asks the store for locked
    notes it has not seen (a conflict copy made meanwhile, a note whose delete was undone), until there is none; it
    reads each row at its turn, and one that moved while its key was derived once more. A note that is open is sealed
    from the text its open copy holds by the turn of the write. One that opens under the new password already (locked
    since a commit the store refused, or by another device) is not written and not named. Selected, it loses what an
    open of it said before, or asked for, and opens by itself; an open of it that is at work then says itself how it
    ends. The end of what it said is an act, and holds only where the row is still on the blob that was opened: one that
    moved is taken once more. One that opens under neither, whose row moved again under the settle, or whose write the
    store refuses, never fails the change: it is left as it is, the log says why, and it is named, by what its row holds
    by then, by one sentence for all three causes: "Notes changed the password. One locked note still has the password
    it was locked with: the one last edited {date}. To move it to the new password, open it with that password." (for
    several: "{n} locked notes still have the password they were locked with: the ones last edited {d1}, {d2}. To move
    them to the new password, open each with that password."). A note in a form this build does not know opens with no
    password here, so it has a sentence of its own: "Notes changed the password. One locked note was locked by a newer
    version of Notes and still has the password it was locked with: the one last edited {date}. Update Notes on this
    device to open it." (for several: "{n} locked notes were locked by a newer version of Notes and still have the
    password they were locked with: the ones last edited {d1}, {d2}. Update Notes on this device to open them."). Where
    notes of both kinds are left, that sentence stands behind the other, without its first "Notes changed the password."
    Each date is the relative one its list row shows. The sentence stands in the attention line (Status), red. A change
    that leaves notes is finished all the same, and the form closes saying nothing. A finished change, whether it left
    notes or not, starts the short sync any write starts (Sync, When), so the notes it moved upload with no further
    trigger.
  - What no wait covers: a quit and the session's end wait for a change that runs, and for no kept commit that the store
    still refuses. That commit goes with the session, as the wraps of the left notes go with the process, so the next
    launch names no note that is on an old password: each asks for the password it was locked with as it is opened. The
    sentence covers what this device held as its change ended: a note that another device locked under the old password,
    and that a later pull brings, is not named.
  - Each write that moves a note to another password (the commit, each note's settle, the move at an open below) is one
    act of the chain with its landing (Order), its derivations before it: a key typed meanwhile is written behind it,
    under the key it left. A change works on `notesMovedAtOnce` notes side by side. An open's last look at the row and
    its showing, or the sentence it ends with, are one act too, so no such write comes between them; each try of an open
    derives under the password the session holds by then. Where the row moved meanwhile the open tries once more: under
    the session's password, and under a typed one where the note refuses that. So it does where that password alone
    moved, but for a note that opened under the one from before, which is shown, and which the change moves or names as
    any other. A row that moves again under the second try ends the open with "Notes couldn't unlock the note. Try
    again.", said after that turn. The write that moves the selected note ends what an open of it said before, or asked
    for, and the note opens by itself.
  - Once a change has moved the notes, a locked note that is there again (an Undo, a key typed as another device's delete
    of it arrived) is looked at when no change runs, by one derivation, and named by the same sentence where it does not
    open under the session's password: it was not there as the notes were moved. So is what an edit wrote after the
    change under a wrap that the list does not have for that note: the change moves the key of an open copy with the
    blob of its note alone, and where a sync had put a newer build's lock in that row by then, what is typed on is
    sealed, into a conflict copy, under the password from before. The end of a session waits for either look. Where the
    session holds no password by then, the note is not named, and the log says so.
  - A locked note that opens under a typed password while the session holds its own, verified one is moved at that
    open, once one keyring read confirms the session's password is still the account's (one KDF; another device may
    have changed it since): sealed under the session's password (one KDF) and written with a compare-and-swap on the
    blob it opened, the copy taking the new blob and key. It is no longer left, and the sentence ends with the last
    one. A keyring that refuses the session's password drops it (the typed one is then adopted as any typed open's
    is); that answer, any other but one that opens, and a seal or write that fails leave the note open on the blob
    it had. The write looks at the session's password at its turn, so a note is never moved to one that a change of this
    device has replaced since. A row or a session's password that moved meanwhile is tried once more, as at any open.
- **A server without this device's notes**: every sync first `GET /v1/keyring`. No keyring there, or one whose `keyID`
  is not the Keychain key's, is no proof that the notes are gone: the server may have opened another database. The sync
  ends before it wrote or sent anything, and the device keeps its key, its session and its open notes. The attention
  line says, red, "This server doesn't have your notes. Check that it opened the right database. The notes on this
  device are safe, and Notes will keep trying.", and each later trigger tries again: a server that has its database back
  is synced with as before, with no password asked.
  - "Use This Server…" beside the sentence opens a window, "Use This Server?", which changes nothing. Where the server
    has no keyring it says "You'll create a new password, and the notes on this device will be sent to this server.
    Notes that are only on your other server won't be."; where it has another's, "You'll enter this server's password,
    and the notes on this device will be added to the notes there. Notes that are only on your other server won't be."
    "Continue" goes to the form that makes a password or to the one that asks for the server's, each a sheet over the
    notes whose "Cancel" goes back to them. The first one's button is "Create Password", as at the setup, the second
    one's "Use This Server". Each comes with an empty field. No Lock press begins while the window or a form of it is
    up.
  - The form reads what the server has once more as it is submitted. A server that has this device's notes again closes
    it, and no key is replaced; one that got a password meanwhile is asked with the typed one; one that has none by then
    turns the form into the one that makes it. A new password is made as the setup's is, with a read before each put.
  - The device's key is replaced only once the server took the new password or its own was entered rightly, in one step:
    an app that is quit before comes up with the old key and the notes. A new password that reached the server and whose
    answer was lost leaves the server with it and the device with the old key; so does a refused Keychain write, once the
    app is started again. The same line stands then, and the window's second text leads to the notes.
  - The session goes on with the new password, and what it holds stays: an open locked note, what is typed, an undo
    offer, a kept commit, which lands with the password it was made for. A password change that runs ends first. No rule
    of the sync is another one for it: the stored epoch is one of a server whose keyring was of the device's key, as
    pages of no other are written, so it is not this server's, the pull walks from 0, and each note that the server
    lacks goes up, a locked one with the password it was locked with. Each device is moved by its own press.
- **A key gone from the Keychain** while the app runs ends the session. What was typed before is written first: the
  editor finishes an input method's composing, and the session and its screen stand until no act is left (Order). The
  session then ends before the screen changes: the password, every open copy, a kept commit, the lock sheet and a Lock
  press running or failed, the undo offer, and every sentence the notes screen shows but one (the sync's, the store's,
  the change form's; the left-notes sentence stays, so after the next unlock it still names the rows that are there).
  The notes screen then stands empty until one more read of the record names the next screen, setup or unlock, as at a
  launch with no key. Local plaintext stays; the notes that wait upload after unlock.
- **A key or a keyring that cannot be read** keeps the item and stops the sync with a sentence of its own in the
  attention line: a Keychain item that cannot be read — "Notes can't read its key in the Keychain. Unlock the device.
  Notes will try again." (the next sync, which an app that becomes active starts, reads it again) — and a keyring that
  does not parse — "The server's password record is damaged. Notes can't sync, lock, unlock or change a password until
  it is repaired." One sentence per state, the same on every screen. The launch meets a failed Keychain read the same
  way: with a keyring on the server, the unlock screen asking "Enter your password." with the Keychain sentence standing
  in its red line until a password is tried, nothing deleted (no keyring is still setup, a failed read still the
  no-connection screen, whose recheck that reaches the record brings the same unlock screen, prompt and sentence); that
  unlock screen reads the Keychain again each time the app becomes active, and a key it finds opens the notes screen as
  a launch with the key does; and the unlock screen answers a keyring that does not parse with the keyring sentence, not
  a refused password.
- Out of v1: rotating the master key. Changing the password does not lock out someone who already has the old password
  and an old keyring from a NAS snapshot; rotation is the answer to that and will use the format byte.

## Client store and sync (NotesSync: LocalStore, Sync)

SQLite through [OneSQLite](https://github.com/at-least/one-sqlite), the release `Package.swift` names; it carries its own
SQLite, so no target imports the system's (`SQLite3`). One file, `notes.sqlite` in the folder `com.newlix.notesapp` of
Application Support: a writer and four readers, each
on a thread of its own, WAL, foreign keys enforced, every commit synced. Every store call is awaited and runs off the
main actor; a write is one transaction, and the seal of a lock runs inside it, so no other write lands between the
read of the text and the row's new blob. A read is ordered after a write only once that write was awaited: two calls
awaited side by side may read the file as it stood before either.

`LocalStore.open(path:)` makes the file and its schema where there is none, the look and the making in one write, and
refuses with `LocalStoreError.otherForm` a file whose stamp (`PRAGMA user_version`) is not this build's, before it
writes anything; the app opens it when its window first appears, behind a progress indicator, and shows "Can't Open
Notes" when the opening fails. The stamp is 2: 1 is the earlier app's. Nothing of an earlier app is carried over or
converted, its files, its Keychain item and its account's records alike. The folder and the Keychain service have names
that app never used, and this one neither asks for the names of before nor deletes what is under them. The app closes
its store in one case alone, an opening that fails once the file is open; `close()` is for a caller that reads the file
afterwards too. It answers true once the file is closed and its `-wal` gone. Where a file of the store is lost or damaged,
or the system does not say whether one is lost, it answers false, with a line in the log, and changes nothing: the
connection that writes stays open until the app ends. "Can't Open Notes" shows the opening's own error then, and its "Try
Again" opens the path once more beside that connection: a log whose database is gone is refused and left as it is.

**Removed texts**: SQLite writes zeros over a text that a write replaces or removes, but it writes them into its log:
the `-wal` file keeps the pages as they were, and the file the text itself, until the log is copied into the file and
emptied. `clearRemovedTexts` does that, by OneSQLite's `emptyWriteAheadLog()`:
- after a lock, once the note is shown locked;
- at the end of every sync run, however it ended: a pulled lock may have replaced a text here, and a deleted note's
  text goes with it;
- at every open, for a program that ended between a write and the call after it.

The call waits for the reads under way, for ten seconds at most, and then as long again for another program that reads or writes
the file; the store's writes wait behind it, and so do the end of a sync and the opening of the store. After a lock the note is
shown locked before the call begins. The app keeps no read open: its longest is the one of all notes (Assumptions), so only
another program makes the call wait long. A call that fails (such a program, a full disk) undoes no write: the note stays locked
and is shown so. The failure is one line in the log (Records, `store`), and the screen says nothing. Nothing is tried again for
it alone: each call takes out all that is left, and the sync that follows a lock by 2 s makes the next one. Where a file of the
store is lost or damaged no later call of that run of the app can, and the line says that instead.

**The store's files lost under the running app**: the app does not look for it. Where the file is deleted, moved or replaced
while the app runs, a save is confirmed into a file that no path leads to, and is gone as the app ends, but for what the server
got by a sync (`aSaveIsConfirmedIntoAFileThatNoPathLeadsTo`). Only the calls that would copy the log see it: a clear and a close
refuse, by one line in the log. OneSQLite begins the store's log at its first page again only while every file is found, so from
the loss on it grows with each save, and nothing bounds it until the app ends or the files are at their paths again.

What it cannot reach: a copy of the files made before (a backup, a snapshot of the file system), and the disk's old
blocks. A file system and an SSD do not overwrite the blocks they are given back, as those of the emptied log.

**Order**: a view starts no task of its own. An act the user asks for (a delete, a new note, an undo, an edit, what a
Lock press does to its note, what a password change writes) goes to the model's one chain, `act`, and begins once the
acts before it ended, so the store hears them as they were made: a Task started for each was seen reaching it in the
other order. Every act is run: a session's screen is left only once no act is left (Flows, A key gone from the
Keychain). A key that reaches the editor after that, before the editor is gone, is written into its note all the same,
an open locked one's under the key it was opened with, but for a note deleted meanwhile, and then the log says so. A
Lock press shows itself at once, and its close of an open note is an act, as is the write of its seal, asked for once
the keyring is read and the key is derived, which hold no other act up. A delete that has to open another device's lock
(Editing) is two acts for the same reason, with the derivation between them. The end of a press that comes to no seal is
one as well, behind the edits typed before it. So what was typed before the press is in the note once it is locked.
Words an input method still composes were typed before it too: the press first has the editor finish them
(`ComposingEditor`), as the Mac's editor hands over finished words alone. A key that reaches the editor of an open note
between the press and the update that holds the editor goes before the close as well. So does what takes the editor
away, a selection, the Preview toggle and a delete of the open note, whose undo is to bring the words back: it asks for
the words first. A landing that takes the editor away asks as well (a sync's, with another device's lock or delete of
the open note or the close of its open copy), and one that leaves it asks for nothing, as asking breaks the composing
off. The words are then an edit as any other. A selection lands the moment it is made; the note it leaves is discarded
and the detail read as an act. A quit of the Mac's app has the editor finish an input method's composing, waits until no
act is left and no delete is between two, no Lock press is at work and no password change is between the send of its
keyring and the end of its settle, and asks again for the words begun meanwhile, until asking makes no act, for
`Waits.quit` at most: AppKit would end the program over them. Where that bound ends the wait, the log says how long was
waited, names the notes whose typing was not written, those whose lock was not, those that are locked and whose former
text may still be in the store's files (Removed texts) and those whose delete was not decided, and says whether a change
was still moving notes, and whether one was asked for that had sent nothing yet. iOS stops an app some seconds after it
leaves the screen, and can end it then: an app that leaves with any of this under way, or with a password change that
has sent nothing yet, holds time of iOS's (`beginBackgroundTask`) until it is done, and where iOS takes the time first,
the log has the same line. How much there is Apple does not say. The end of a session asks and waits the same way, with
no bound, but for no Lock press that is not an act yet, which seals nothing. It waits for a password change, which would
else leave notes on the old password with no word of it, and for the looks at locked notes that are back or that an edit
sealed (Change Password), which a quit leaves. An edit's text is shown the moment it is typed (`editTyped`), on an open
copy as on a plain note and over a refused edit's text: the detail shows it until a read of the list lands with no edit
of the note left waiting, whatever the row holds by then, or until the store has it in a conflict copy beside a newer
build's lock, which ends the open copy (Editing); a refused edit's stands until the store takes one, over a copy closed
and opened again too. A read of the list lands only when no later one was issued in the session, the store's reads
running side by side. The notes screen is entered only once its list is read and its empty notes discarded, so no frame
shows it empty or without a selection. The close of the copies whose row a sync changed is an act, behind the edits
typed by then.

```sql
CREATE TABLE notes (
  id           TEXT PRIMARY KEY,   -- lowercase UUID, chosen by the caller
  text         TEXT,               -- NULL exactly while locked and on tombstones
  blob         BLOB,               -- the locked note's bytes (Crypto); non-NULL exactly while locked
  edited_at    INTEGER NOT NULL,   -- unix ms, caller-given at each write, server-given on pull
  base         TEXT NOT NULL,      -- the versions this content was made from: JSON, its keys sorted; {} = never uploaded
  deleted      INTEGER NOT NULL,   -- 1 = tombstone awaiting its delete upload
  waiting      TEXT NOT NULL,      -- what is to go up: 'no', 'edited', 'rewrapped' or 'lost' (below)
  sent         TEXT NOT NULL,      -- JSON list: the SHA-256 of each blob put for this note and not answered
  typed_copy   TEXT,               -- a locked note's: the id of the copy that holds what was typed into it here, and the
                                   -- revision that this device's last write of that one took (Editing)
  revision     INTEGER NOT NULL,   -- guard token: each write of a content takes the "revision" counter's next value
  CHECK (typed_copy IS NULL OR blob IS NOT NULL),
  CHECK (waiting IN ('no', 'edited', 'rewrapped', 'lost')),
  CHECK (
    (deleted = 1 AND text IS NULL AND blob IS NULL)
    OR (deleted = 0 AND (text IS NULL) != (blob IS NULL))
  )
);
CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);  -- "resume" = pull point, "epoch", "resync" flag,
                                                                      -- "revision" = the last revision a write took
CREATE TABLE resync_seen (id TEXT PRIMARY KEY);                       -- ids the current resync walk has returned
```

`waiting` is `edited` after a change of the person's that no accepted save has caught up with, `rewrapped` after a
password change sealed the same text again (an `edited` note stays so), and `lost` where nothing changed but the server
no longer has this version.

**Editing**: the editor writes to the store on every change (a new `revision`, `edited_at = now`, `edited`), so the
store holds what was typed once the write of the last edit ended. Every write of what a note holds, the editor's and a
sync's, the inserts of a create, an undo, a pulled note and a conflict copy included, takes the next value of one
counter kept in `sync_state`, written as the file is made, never a value taken before: a note created, edited, deleted
(removed, never uploaded) and undone during its first upload must not come back on the revision the upload read, or the
answer would end the wait of the undone edit; and the revision alone says whether somebody wrote a copy since this
device did (`typed_copy`, below). A write of what a note stands on or waits for (`base`, `waiting`, `sent`) leaves the
`revision`. `writeEdit` writes a typed text and answers which row took it, as one whose row changed meanwhile ends as an
edit does that meets another device's at a push ("What a sync decides", the table):
- The row holds another text ("text / another text"): the note takes the typed text on the base its row stands on, and a
  new note (new id, base `{}`, the row's `edited_at`) holds the row's text under the same `Conflicted copy of` line,
  dated by that time; both wait.
- The row is locked ("text / locked") and the text was typed into a plain note: the row stays as it is, and a new note,
  made and dated the same way, holds the typed text. One spell of typing has one such copy: the locked row names it
  (`typed_copy`), whether the edit made it or the table's row of a push or a pull did, and what is typed on goes into it
  while what stands under its line is what the edit was typed over. The line stays as it was made, with the title and
  the time of then, wherever the device is by now. A copy that the person or a sync wrote since this device did, its
  line alone too, is the person's: it stays, no press on another note locks it, and what is typed on goes into a new
  one, which is named. The row keeps the revision of this device's last write of the copy beside its id (`TypedCopy`),
  which says nothing of the text, as a digest of it would once the copy is locked or deleted; a row of an earlier build,
  which has the id alone, gets a new copy. A Lock press on the note seals the copy that the row names, where it is not
  the person's, under a key of its own, as its text was meant to be locked, and the note the other device locked stays
  as it is. A press that locked its note, or found it locked by another device, leaves no editor over its text: it ends
  in the landing that shows the note locked in the list (`Session.showWritten`), whatever becomes of the read of the
  list after it, and the note does not open by itself (App).
- The text was typed into an open locked note, and the row holds another content than the edit was typed over: the note
  takes the typed text, sealed, on the base its row stands on, and a new note, dated by the row and waiting, holds what
  the row did: a locked conflict copy (Crypto) of a blob, a conflict copy of a text. The typed text is sealed under the
  open copy's key where that copy is of the blob the row holds, else under the key of the copy it was typed over.
- The row is gone, which another device's delete leaves ("anything living / deleted"): it is made again with the typed
  text, sealed where the note was open and locked, on base `{}` and waiting, and its push meets the deleted row and
  brings the note back. So is a note discarded on
  this device as empty and typed into since (left and selected again, its discard had its turn after): a tombstone of it
  holds the text again on the version it stands on.
- The row holds a locked note of a form this build does not know (Crypto) and the text was typed into an open locked
  note: the row stays as it is, as under a text typed into a plain note, and the typed text goes, sealed under the open
  copy's key, into one locked conflict copy, which the row names. The note's open copy, which holds the text from
  before, ends in the landing of that edit, though the sync that brought the row goes on: shown again, that text would
  be typed on over what the conflict copy holds. The note stands locked from then on, as a note that another device
  locked over a plain text does, and what was typed is opened and typed on in the conflict copy. A key that reached the
  editor before it went is an edit of the same run, and goes into the same conflict copy, whose own open copy, where it
  has one, ends with it and opens again with that key in it (`Session.takeEdit(of:intoTheCopy:beside:intoLock:in:)`).
  Emptied, it is not written.
- The edit left no text, and its row is gone, or was typed into plain and is locked: it brings nothing back and makes no
  copy, and a copy that holds what was typed before keeps it. The log says so. An open locked note that is emptied over
  another device's blob is an edit as any other: it takes the empty text, and the blob is the copy's.
- The person deleted the note on this device (`Session.deletedHere`): nothing is written, and the log says why, as for
  every typed text that is not written.

Nothing of this is said on the screen.

What is typed into an open locked note is stored in no plain note, in whatever order the writes come. Whether an edit
was typed into a plain note or into an open locked one is known as it is typed, by what the editor was given
(`EditedNote`): by its turn a sync may have locked the note and the session's password opened it, or closed the copy.
One thing is known only by the edit's turn: a Lock press of this device's that has sealed the plain note since makes it
an edit of that locked note (`EditRun.isSealedHere`), as the words that an input method still composed are asked for by
the very landing of the lock (Order). They are sealed under the lock's key, and what else the row holds by then, a text
the press sealed that the editor did not show or a lock that came from another device after this one's, goes to a locked
copy by the rule above; where that lock is of a form this build does not know, it is the words that go into a locked
copy. The note stays closed with them: an open that began by itself over the other device's lock meanwhile ends there
(`OpenEnd.lockedHere`). Where the press found the note locked by another device already, it sealed no note that these
words were typed into, and they go into a plain copy as any typed over that lock. A refused edit of a plain note is
shown on over the lock of this device or another once the note opened, and by then it is an open locked note that is
typed into. The run of such edits has the open copy's key from then on (`EditRun.key`), and is a locked note's by that,
whatever the store holds of it: also where what was typed went into a conflict copy.

The editor shows the store's text once the list is read after the last edit (Order, above): a sync that replaces an
open note's text (another device's edit) is followed by the editor, which shows the new text with the caret at its end;
a sync that removes the open note closes its editor. The editor follows once the whole sync has ended, later than the
pull's write, so an edit says which text it was typed over and the store looks for that text in the transaction that
writes. It is what the store last held of the note as the editor knew it: the text the editor held before the edit, or
the blob the open copy is of, then what each later write of this device's left, a refused edit left out (`EditRun`): an
edit, and a move to another password. So keys typed one after another, one after a refused one, one after the note's own
push and one typed while this device's password change moves the note make no copy. A plain note's run ends once a read
of the list gives its typing back; an open copy's lasts as long as the copy, and goes on over the note opened again
where the editor still shows a refused edit, or one that waits. A run of a plain note that went on so, and whose text
then went into a conflict copy, ends with that read too: the open copy shows its own text again, and begins a run over
it. A note left while edits of it wait shows
them to one who comes back, and goes on from them. The Mac's editor keeps the text it shows while an input method
composes in it: the words then come typed over that text, and a composing that ends with nothing typed gives way to the
note's text. The content is what tells, as an answered push moves `base` alone. A row that holds the typed text already
makes no copy. An empty note is discarded when it is left (the selection moves off it or clears, and is not on it again
by the turn of that act) and each time the notes screen is entered, by the store's one rule (`discardEmptyNote`): it
goes as any deleted note does (below), and a note with text or a locked one stays. A write the store refuses keeps the
typed text on screen and says "Notes couldn't save this change. Your next change saves the note." — red, where the user
is, no retry button: the next change writes the whole text again, and leaving the note drops it (the row too, once it is
empty); an open locked note's refused write is the same: the copy stays open, the typing stays on screen. A read the
store refuses keeps the list as it was and says "Notes couldn't load your notes. Notes will try again." The edit's
stands under the open note; a refused create ("Notes couldn't create a note. Try again."), delete ("Notes couldn't
delete the note. Try again.") or undo ("Notes couldn't undo the delete. Try again.") says it in the attention line
instead, where it happened; a refused read stands under the open note, or in the attention line when none is open. A
refused read that a later one overtook says nothing, as the later one says how the list stands. The kinds stand beside
each other, and each ends with the next attempt of its own kind that lands (an edit's also when its note is left, an
undo's also when its offer ends; a delete whose note is gone already, or that leaves it for another device's change, has
landed too). The discard of an empty note is a kind of its own, which nobody pressed for: refused, it says the delete's
sentence, until a discard lands or none of the notes it was refused of is there and empty. Only the sync trigger waits 2
s. Deleting a note whose `base` and `sent` are both empty removes the local row; any other becomes a tombstone (`deleted
= 1`, no content), as a put that got no answer may have made the note on the server. A delete takes the content that the
screen showed as it was pressed, and none that the screen did not show: the press keeps it by its digest, `deleteNote`
is given what the store holds where that is it, and a row that holds another by its transaction stays as it is. The
screen shows the row's, and the attention line (Status) says "This note was changed on another device. To delete it
anyway, delete it again." The next delete is one of what is shown then, so a change that arrives between the two asks
once more. A sync that brought the same content on other versions or with another edit time changed nothing. What this
device wrote or sealed since the press is its own (`PressedDelete`), and what was typed here and is not written yet goes
with the note. Where the note stays, an edit that the store refused gives way to its text, and the log says so, and one
typed since the press goes on and ends the sentence. Of a note that is behind a lock the screen shows no text, and a
sync or a Lock press can have put another one under that lock since the last one was shown, with the list's date alone
as its sign. So the session keeps what the screen showed last of each such note, from the lock that hid it on
(`shownBehindLock`, digests alone, as a text can be long), and a delete takes that alone, wherever it is pressed; it
keeps it of a deleted note too, which another device's edit can bring back behind a lock. The record ends as the note's
text is on the screen again. Where the screen says that another device locked or changed the note, by a prompt that
comes with that lock, by the sentence of a Lock press or by that of a delete, the lock that it says it of is what was
shown, and one that comes behind it is not. A note whose text the screen has not shown in this session has no record,
and is deleted as the list has it. Another device's lock of the text that was shown last is the same note: the password
that the session held at the press opens it to that text, between the act that found the lock and the one that deletes.
What this device writes between the two is its own: a password change moves the lock, and an edit goes with the note
that is deleted, or on with the one that stays, with no sentence. A lock that the password does not open is another
content, as nothing here says what it holds. `deleteNote` deletes a living row alone and returns what it took, one value
that `restore` alone takes: a delete of a row already deleted here (a tombstone waiting to upload) writes nothing, says
nothing and offers no undo. The undo writes the content, the date, `base`, `sent` and `typed_copy` as they were, waiting
as `edited`, where there is no row or a tombstone. Where the note is there again by then (another device's edit met the
delete, and a pull brought it), that one stands, and what the delete took becomes a conflict copy, a locked one for a
locked note, unless the note holds the same: the versions do not say whether it was made from the text that was deleted.

**Guarded writes**: what an answer to a put makes of a note is written by `UPDATE … WHERE id = ? AND revision = ?`, with
the `revision` read before the network call. If no row changes, the user edited meanwhile: skip the row; the next sync
handles it. This is the only protection of what is typed while a push is on its way, so it applies to every rule below
for the answer of a put. A page needs none: it is decided inside the transaction that writes it, so no write of the
app's comes between, and a note the app put there while the page was on its way meets the row. Five writes are not
guarded by `revision`, and none touches content: an accepted push whose guard refused it, and the answer that shows this
device's own save, move `base` alone on a row still on the sent base (Push); the hash of a blob about to go up is
written into `sent` by the transaction that reads the note, and a refused blob's is taken out; and the resync sweep's
conditions (living, not waiting, uploaded) are read in the write itself.

`Sync` is an actor; one sync runs at a time. The app gives it the device's locale and calendar, whose time zone dates
the undecryptable sentence and the line of a sync's conflict copy. A run of a sync is: keyring check (Flows, A server
without this device's notes), push, then pull, all three on one start of the server (Server contract, Versions): each
put carries the `epoch` of the run's keyring answer, and each page has to be of it. A 412, or a page of another epoch,
ends the run before anything more is sent or written, and the sync begins again from the keyring: a restart of the
server within a sync costs that one more run and is not seen, and a server that opened another database is found by its
keyring. Where the run that began again ends the same way, the sync ends as a problem of the server (Push), as a server
that gives a new epoch with each answer would keep it going for ever; a restart after a run that ended otherwise is
met as a first one is. A call while a sync runs waits for it, and one more sync runs for every caller
that arrived meanwhile, each getting its status: an edit made during a sync is pushed as soon as that sync ends, not at
the next trigger. A run that leaves something to go up (a note kept over the server's row, one the server lost, a
conflict copy, whether the push wrote it or the pull) is followed by one more run, once per sync; the last run's status
is the sync's.

**What a sync decides**: one decision for a row that a page brought to a note that does not wait, and for a row that a
409 brought to a note that does. A page's row for a note that waits is skipped, as its push meets it, but for a note on
an empty base (one made again by a key typed after another device's delete): deleted before it went up, it would leave
nothing to push, and the server's note would stay unseen here, so the page's row is decided as a 409's is. The row's
`versions` against the note's `base` have four answers (`RowStanding`, made there alone): the same; the row covers the
base (the server is newer); the base covers the row (the server's database went back); neither (two contents made
apart).

First, for a note that waits: where the row's blob is one of `sent`, the row is this device's own save, whose answer was
lost. `base` becomes the row's versions, `sent` is emptied and no copy is made; the note goes on waiting only where it
holds another content than the row by now. Like an accepted save's, this moves the base even where the app wrote
meanwhile.

A note without an unsent edit (`no`, `lost`, `rewrapped`):
- the same → nothing;
- newer → take the row; remove the note where the row is deleted. A `rewrapped` note takes it too: it opens with the old
  password, and is moved to the new one when it is opened (Crypto, Change Password);
- the server went back → the note stays and is `lost`: it goes up with `same_as_base`, under the name it had;
- neither → the table.

A note that waits meets neither of the first and the third, as the server takes a put whose base covers its row: a `lost`
one's, and a `rewrapped` one's as an ordinary save, its blob being no saved version. A 409 that says otherwise is a bad
response: met as another device's save, its row would leave one more copy at each sync.

A note with an unsent edit (`edited`): the table, always. "On both" is the base joined with the row's versions, for each
epoch the higher number; what stands on both waits as `edited` and never goes up with `same_as_base`, as it is no saved
version.

| Here | Server | Result |
|---|---|---|
| text, or locked | the same text, or the same blob | The note stands on the row's versions and does not wait. |
| text | another text | The note keeps its text, on both, and waits. A new note (new id, base `{}`, waiting, `edited_at` = the row's) holds the server's text under the line `Conflicted copy of “<local title>”, <yyyy-MM-dd HH:mm>` (device-local time to the minute), separated from it by a blank line; a line break in the title is a space there. |
| anything living | deleted | The note stays, on both, and waits: its save undeletes it. |
| deleted | living | The server's content wins: take the row. |
| deleted | deleted | Remove the local row. |
| text | locked | The lock wins, so nothing replaces it on the server: take the row. The text becomes a conflict copy as in the second row, which goes up in the same sync. |
| locked | text | The lock stays, on both, and waits. The server's text becomes a conflict copy, its title the first line of that text. |
| locked | locked, another blob | The lock here stays, on both, and waits. The server's blob becomes a locked conflict copy (Crypto), dated by the row. |
| locked | locked, in a form this build does not know | The server's lock wins, as over a text: take the row. The lock here becomes a locked conflict copy, which goes up in the same sync. |

A save whose answer was lost is no longer known for this device's own once another device has typed on from it: the two
meet as any two texts, the note goes on with the older one, and the newer one, made from it, is in the copy.

The table never makes a loop: a conflict copy is a new note with an empty base, which the server accepts, and what it
leaves waiting is pushed again in the same sync, once (one more conflict in that push waits for the next sync). A row is
opened only when its content is taken or compared. A 409's `current` and a page's rows are read under the id this device
asked for: a 409 whose `current` names another note, and a page that names one twice, are bad responses.

Two texts are the same where their bytes are, here and wherever a store, a delete or an editor asks (`isSameText`,
Note.swift). An accent typed as one character or as two is one text to Swift's `String` and two here, and makes a copy: a
password, a path or a command that a note keeps in the one form does not do for the other, and two devices that each took
theirs for the other's would hold different texts under one version, with nothing left to say so.

**Push**: the snapshot is the waiting notes' ids: those with an empty base first, then the oldest edit first (ties by
id). So a conflict copy is on the server before the note it was made from replaces its text there, however the sync
ends, but for a copy that an edit makes while the push runs, which goes up with the next run (the text it holds is in it
on this device and in the server's `revisions` until then), and one the server refuses, most often as too large with the
line that heads it. Such a copy may never go
up, so it does not hold its note back: the text is then in that copy on this device alone, which the sentence of a 413
names, and in the server's `revisions`. Each row is read again right before its own request, in one transaction
that encrypts it (a locked note's stored bytes, under the master key as a text) and writes the blob's hash into `sent`,
so a note edited while earlier notes uploaded goes up with its latest text and guard, and one typed into just then is
not left behind the notes that follow it. Only then the `PUT`, with `base` and, for a `lost` note, `same_as_base`.
- 200: `base` becomes the answer's versions, `sent` is emptied and the note does not wait; if the note is deleted,
  remove the local row. An edit or a delete made during the note's own upload moves the base all the same and still
  waits, and so does a note whose delete went up and was undone meanwhile: left on the sent base, its next push would
  meet this device's own upload.
- 409: the decision above. Written, it empties `sent`; one whose write the app's own beat leaves it.
- 412: this transmission wrote nothing, as the server has been started since the keyring was read. The system may send a
  put again by itself where a connection broke, and the server may have taken the one before the start. So the note goes
  on waiting as it did, its `sent` as well, and the run ends (above). What this costs is a tombstone for a note that was
  never saved and is deleted then.
- What empties `sent` is one of the first two, or a page's row decided for a note with an empty base; a 400 or a 413 takes
  out the hash of the blob it refused and no other, as it refuses the same bytes at each transmission; any other end
  leaves it, as the server may hold the blob.
  The newest `sentKept` stay: a save forgotten that way would be met as another device's text, at the cost of a conflict
  copy, a plain one where the note was locked since that save.
- 413 on one note: mark it failed in memory, show "“<title>” is too large to sync. Shorten it or split it.",
  continue with the next note. A sentence names a note by the beginning of its title: at most `mostShownOfATitle`
  characters and `mostScalarsShownOfATitle` Unicode scalars, read from the first `mostReadOfALine` Unicode scalars of
  its line, with "…" where either leaves something out, as the first line of a note too large to sync may be all of it.
  Such a name can differ from the list's row: a marker that ends past what is read stays as written.
- 400 on one note: mark it failed in memory, show "“<title>” couldn't sync. Copy its text into a new note.", continue
  with the next note. A 413 anywhere in the sync makes its message win. A locked note's title is unreadable, so both
  name it by its edit time, as the undecryptable sentence does: "A locked note last edited <relative date> is too large
  to sync. Shorten it or split it." and "A locked note last edited <relative date> couldn't sync. Copy its text into a
  new note." A delete has no text to shorten or to copy, and nobody finds its note in the list: both say "A deleted note
  couldn't sync.", and only where no note with a text or a lock was refused, before it or after it, as their sentences
  tell the person a way out and this one does not.
- Network error (`connectionLostCodes` in URLSessionNotesAPI.swift: the device is offline, or the connection broke,
  while it was being secured too): end the sync silent; nothing is lost, the next trigger retries — unless the server
  already refused a note in this sync: the too-large or rejected message is shown even when the pull, or a later run of
  the sync, then goes offline, since that note will not sync until the user acts. What a run was refused stands in the
  runs after it, until the note's next put is answered otherwise, or the note waits no more or is gone. 5xx or a bad
  response: end it with "Notes couldn't sync. The server had a problem. Notes will try again.". A 404: "A server of
  another form" (Flows). A certificate not to trust (`untrustedServerCodes`, beside the others): "Notes couldn't sync.
  The server's identity couldn't be verified. Notes will try again." (red), as nobody is offline then and it ends only
  once somebody sees to it. A server that breaks every connection as it is being secured shows no certificate, cannot be
  told from a line that breaks, and is silent.
- Anything else that ends a sync — the store failing on this device, a 400 or 413 outside a note's own upload — ends
  it with "Notes couldn't sync. Notes will try again." (secondary: the next sync tries the same again). The key reader
  throws the Keychain's failure alone (a typed throw), which ends it with its own sentence above.
- A sync, once started, runs to its end in a task of its own: a caller's cancellation (a closed window, a keystroke
  that restarts the debounce) neither stops it nor takes the answer from the callers waiting on it.
- A blob that fails to decrypt ends the sync with "A note last edited <relative date> couldn't be decrypted. Notes
  can't sync until it is repaired. What you write stays on this device." — the title is unreadable, so the row is named by
  its edit time, the time the list gives it once the row is pulled, and the retry meets the same row, so no retry is
  promised; nothing past that row is
  written, and the resume point never passes it.

**Pull**: the resume point, the epoch and the resync flag are read once as one value when the pull starts, then carried
as a value; the pull is their only writer, and writes the three together. A file that has none of the three rows had no
pull yet; one that lacks a row of the three beside another, or holds something else in one than a pull writes, is damaged:
the pull does not begin, and the error names the row, the length of what it held and how it is mended
(`LocalStoreError.damagedPullPoint`). Where the run's epoch is the stored one, the pull begins at `resume`. Where
it is another, this is a full resync: the pull begins at 0, and remembers every id it returns (a walk of one page starts
its id list afresh before it sweeps). `GET /v1/changes?since=…` until `more` is false; a page of another epoch than the
run's is not written, and ends the run (above); a page whose `next` is behind the point it was asked from, or on it with
`more`, is a bad response, as versions of `{}` in an answer are, and so is a page of no rows whose `next` is not the point
it was asked from. A pull whose pages never end, each right by itself, is ended too: a run takes `mostPagesOfARun` of them,
far more than an account has, and says "The server had a problem"; what it took is written, and the next sync goes on from
there. Nothing else that a server answers keeps a sync going: a run puts each waiting note once, a sync pushes again once,
and begins again once in a row where the server was started anew. The page's local rows are read in one query
(`WHERE id IN (…)`), decided and written in one local transaction per page, which saves `resume = next` and `epoch` too.
A write of the page that does not find its note as it was read there is a mistake of the app's own: the error names the
note, and the sync ends with nothing of the page written. Per row: "What a sync decides" where the note is here, and
else it is inserted, but for a deleted one. A row on the note's own base is this device's own upload come back, so the
device's `edited_at` stands and a just-edited note does not move in the list by the clock difference. A row taken or
inserted has `edited_at = row.updated_at`.
After a full resync, every uploaded living note that does not wait and whose id the pull did not return was lost in the
restore: it is `lost` and keeps its base; the same sync's second run puts it back.

**When**: app launch, app becomes active (on the notes screen alone: the no-connection screen rechecks instead, and no
sync runs on the unlock and setup screens: the unlock screen reads the Keychain again, Flows), at once when a lock or a
Change Password finds that the server does not have the notes (Flows), and 2 s after the last edit — a delete, an undo,
a discarded empty note, a lock and an edit to an open locked note included; a lock of a note the session holds open
writes nothing and schedules nothing; creating a note is not a trigger, its first edit is. Pull-to-refresh is not
offered: it would duplicate the automatic triggers and has no gesture on macOS.

**Status**: no constant status display. One line at the bottom of the note list, one row whatever it says. Its words are
the first of these that stands: the sentence of a note that a delete left (Editing; red, the answer to the last press,
until the next delete, Undo or New Note is pressed, the note is typed into, left or gone, or another one is selected;
its note stays in the list whatever the search says, and an open note has the sentence under it only as its own), that a
password change failed whose form was closed by then, "The password change didn't finish." and why (red; until the next
delete, Undo or New Note is pressed, another note is selected or the form is opened again; that the locked notes here
wait to be moved, only until they are; on a server without this device's notes it stands behind that one's sentence in
the same row, with its button, and has no why of its own where that is it), a sync failure's message (red where the user
must act or the sync stopped, secondary where the next sync heals it), that of a server without this device's notes
among them, red, with "Use This Server…" at the row's trailing edge (Flows), the store's refusal of a create, delete or
undo, or of a read while no note is open (red; `Decisions.refusalSaidFirst` says which of several is said: a refused
restore's sentence stands where "Note deleted." stood, ahead of any other, with the button and as long as it: until the
next Undo or delete; then the newest of a create's and a delete's; a read's last), a kept commit's sentence (Crypto,
Change Password; secondary: it lands with no action of the user's), the sentence naming the locked notes a password
change left on the old password (red; it names each locked note in the list whose blob has the wrap of a left one: what
is typed into it, a conflict copy of it and an undone delete keep the wrap; of a note in a form this build does not know
the wrap is every byte, which its conflict copy and its undone delete have too, while what is typed into its editor goes
into a conflict copy that has the wrap of the open copy it was typed into; and a move to another password, here or on
another device, makes another; so a delete, an undo and a pull change it with no action of their own; a change that
fails leaves it, a relaunch and the move to another server end it, and it yields to every line above), "Notes changed
the password." where the form of a change that left none was closed by then (secondary, and as long as the failed
one's), and — for the five seconds after a delete — "Note deleted." (secondary). While an undo offer stands, the Undo
button sits at the row's trailing edge whatever the words: a sync message that stays up never takes a delete's five
seconds back with it. On iPhone its target is 44 pt high and 44 pt wide, and the list's row lines up left and right with
the search field. On a compact width, where the open note covers the list, the same row stands under the open note while
that shows no lock failure and no store refusal; a regular width has the list's row alone. A healthy sync, an offline
device and a note waiting to sync show nothing; they resolve on their own.

## App (app/Notes)

- Server host: a build setting, `NOTES_SERVER_HOST`, which reaches the app by its Info.plist (`NotesServerHost`); the
  app puts `https://` before it (`ServerAddress`) and has no setting of its own for it. The repository is public and
  does not name the user's server. A Release build is given it from `~/dotfiles/config/notes/server.xcconfig`, a file of
  the user's machines alone, by a word of xcodebuild's, and one with no host fails and says the word
  (`app/server-host.sh`). The project does not include that file itself, as OneGate's standard takes no xcconfig in a
  `project.yml`. A Debug build, and so every test, has `notes.example.com` from `app/project.yml`.
- A local store that will not open shows one screen, "Can't Open Notes" over "Notes can't open its notes on this
  device. Restart the device, then try again. Notes that finished syncing are safe on the server.", with a "Try Again"
  that opens the notes afresh; no loop — a store does not heal by itself. The refused open leaves the store's files where
  they are and makes no other in their place, and the log has OneSQLite's words whole. Where the file is empty, or gone,
  and no log with bytes is beside it, the open is not refused: it makes a new store, as at the app's first start, and what
  was never sent is not in it.
- Screens: setup or unlock (when the Keychain has no master key), `NavigationSplitView` with the note list (newest
  first, ties by id, in-memory local search, New Note, swipe to delete, on macOS the File menu's Delete Note too, which
  no key presses (a key held down is sent over and over, each delete selects the next note, and Undo brings the last one
  back alone) and which is on only while the Notes window is the key one, as its Undo is seen there alone, with a
  five-second Undo offer, which ends as Undo is pressed and stands again where the store refuses it, with no end but the
  next Undo or delete, as its sentence says to try again — a locked note like any other, whether the session holds a
  copy open or not (the delete closes the copy); the Undo brings it back (Editing) and selects it at once when the
  delete had cleared the selection: a locked one shows its locked state, the prompt or the automatic open, with no wait
  for a sync; on macOS a delete of the open note selects the note that stands at its place then, but none where the
  search had hidden the deleted one, and leaves a note chosen meanwhile) and a plain-text Markdown editor with a Preview
  toggle that every change of the selection, and New Note, turns back to the editor. An empty list says "No Notes" on
  the list's background, not in a row. Change Password is one form that closes when a change finishes, with one entry
  point on iPhone, the list's toolbar (a key glyph, "Change Password"; a gear promises a list of settings): the open
  note's toolbar keeps New Note and the note's own buttons. It is a sheet on iOS, a window of its own on macOS (titled
  "Change Password"), opened by the app menu's "Change Password…" (⌘,) in place of the stock "Settings…" (a Settings
  scene keeps that item beside a replacement); the sheet's title is inline in its bar, since the form's own button says
  "Change Password"; both close on a change that finishes, and both go with the notes screen when its session ends. The
  macOS window holds the form only while the notes screen stands; opened on another screen it says why there is no form:
  "Notes has no password yet. Create one in the Notes window." on setup, "Notes can't reach the server. Connect to your
  tailnet to change the password." on the no-connection screen, and "Unlock Notes in its window to change the password."
  on every other. macOS starts on the newest note and carries New Note and Lock in the File menu (New Note ⌘N, then Lock
  Note ⌘L); New Note writes a note only inside a session, so the menu's is disabled on the setup and unlock screens. New
  Note over an empty note already open writes nothing and focuses that note's editor, wherever the focus was. The sync
  status is the attention line at the bottom of the note list (see Status).
- Every list row is two lines: the title, then the row's relative date (the one the sync's and the left-notes
  sentences use) followed by the note's second line when it has one. A locked row reads "Locked Note", or "Locked
  Conflicted Copy" (Crypto), over a `lock.fill` glyph before its date, so both its lines start at a plain row's edge. A
  locked note shows a password prompt in the detail; unlocking opens it for this session
  only, and locking asks for the current account password when the session holds none (the same one the keyring
  verifies), because a typo there would seal the note with no way back. With the session's password, Lock seals
  straight away — the note reopens under the same password, so the confirm would guard nothing — and the sealed
  note's detail stays on the locked state (an Unlock press reopens it): the press ending back in the editor would
  read as nothing happening. That Unlock is a prominent button on iPhone like the forms' submits. Left and selected
  again in the same session, a note this session sealed stays on that look: nothing opens it by itself, a sync or a
  finished password change included, while the row is the one this device sealed. A pull that replaces it (another
  device opened the note and locked it again) ends that: the note is no longer one this session sealed, whatever this
  device writes to it since, and selected, it opens by itself. The one exception is a note that a Lock press found
  locked by another device: it has this same look from the press on, whichever password it was locked with, and nothing
  but its Unlock opens it until it is left. An open the session's password starts on its own (a locked note selected
  from the list) shows no button while it works; when the store will not give up the row or the blob is in a format this
  build does not read, its sentence stands with this Unlock under it, which tries the open again; a blob that refuses
  the password asks for the one it was locked with (below). Each time a note becomes locked while it is selected, its
  locked state starts fresh, with no sentence from an earlier spell.
- An open locked note's Lock Note button shows the `lock.open` glyph (a press locks it again); a plain note's shows
  `lock`.
- One Lock press and one Unlock press at a time: the toolbar's Lock Note, the menu's and the locked detail's Unlock
  are disabled while their flow runs, and the editor takes no typing while a press does. Each form has its own
  working state and failure line, cleared before each attempt and when the form closes, so the form opens with no
  sentence. While a change runs, its sheet's Cancel is disabled and no swipe closes the sheet, as the lock sheet has it.
  The Mac's window can be closed all the same: the change goes on, and the attention line says how it ended (Status).
- A lock's keyring read that fails for transport says "Notes can't reach the server to lock this note. Connect to your
  tailnet and try again."; any other answer says "Notes couldn't lock the note. Try again." A keyring that does not
  parse says the keyring sentence (Flows), and a server without this device's notes says that sentence, on the press's
  line or in the sheet, and starts a sync. Locking an open copy again writes nothing of its own: once the edits before
  it ended (Order) the store holds its latest blob, so the row keeps its last edit's date, and the detail keeps the
  just-sealed look until Unlock is pressed or the note is left; left and selected again, a note this session did not
  seal opens by itself. A note is locked under the session's password alone. A press that began with it needs it to be
  the session's still as the seal is written, and a typed one is taken where the session holds none and becomes its own.
  So a press that a password change overtakes, or whose password the session dropped meanwhile as stale, seals nothing
  and says "Notes couldn't lock the note. Try again.", and puts no password back. A press that finds its note locked by
  another device locks the copy of what was typed into it here, where one stands plain (Editing), closes its sheet and
  says nothing: a refused edit's own sentence stands on under the note. Where it cannot lock that copy, a press under
  the session's password says "Another device locked this note first. What you typed here is in a conflicted copy that
  isn't locked. To lock it, open the copy and press Lock.". Two refusals keep their own answer there: a server without
  the notes (Flows), and a record that refuses the session's password, which opens the lock sheet. The sheet stands with
  the failure's own sentence, and its next try locks the copy; its Cancel after a failed try leaves the sentence of the
  copy under the note. A failed press's sentence stands under its note until the selection leaves the note, the session
  ends or Lock is pressed again, on this note or another.
- The typed unlock has two sentences: a wrong password, a moved or tampered blob and a failed KDF say "That password is
  incorrect. Try again." and clear the field; a blob in a format this reader does not know says "This note was locked by
  a newer version of Notes. Update Notes on this device to open it." and keeps the typing. Opening is local crypto: no
  open waits on the server, offline or with the keyring unreadable or damaged. A password a typed open succeeds with
  becomes the session's only while the session holds none and only once the keyring opens under it (one read and one KDF
  after the note is already open; offline it is not adopted): a password that opens one note is not the account's by
  that alone. A typed password the note refuses is checked the same way (no read when it is the session's own): one the
  keyring opens under says "This note wasn't locked with your current password. Enter the password it was locked with."
  and is adopted if the session holds none; one the keyring refuses is the wrong-password sentence. A keyring that
  cannot say keeps the typing and says why, never that the password is incorrect: out of reach "Notes can't reach the
  server. Connect to your tailnet and try again.", one that does not parse the keyring sentence (Flows), any other
  failure "Notes couldn't unlock the note. Try again." Both refusal sentences empty the field. An open with the
  session's password keeps it on the format error. Refused by the note's blob, the detail stands at once the prompt for
  the password it was locked with, under "This note wasn't locked with your current password. Enter the password it was
  locked with.", a later typo in it included. One keyring read runs beside it only to tell whether the session's
  password is stale: a keyring that refuses it drops the session's password and, while the prompt still says the
  sentence above, turns it to "Your password was changed on another device. Enter that password to continue."; any other
  answer changes nothing. A refusal is told as another device's change, here and at a seal, and drops the session's
  password, here, at a seal and at an open under a typed password, but where it may be this device's own: the session
  holds another password by then, or a change of this device's that was sent has no answer yet as the refusal comes to
  its turn. The press or the open then ends with no word of another device, and all three wait for that change's end
  (`landTheRecordsRefusal`). One that the record took leaves the password it gave, the refused one again too. One that
  another device was before drops the session's password and says so, under the prompt and as the press's line. One that
  ended with no word of who was first (its answer was lost, and the read of the record behind it failed or found a
  record that the new password does not open) drops the refused password, as the record refuses it, and names no device:
  with the read failed too, this device's own change may be what stands there. The prompt keeps "This note wasn't locked
  with your current password. Enter the password it was locked with.", and the press "Notes couldn't lock the note. Try
  again." So it is for a refusal of that password later in the session, until an open's look or a Lock press finds that
  the record opens under it once more (`Session.changeInDoubt`). A refusal of the session's password by the keyring on a
  seal is never a typing mistake either: it says the changed-on-another-device sentence, and a Lock press refused that
  way opens the lock sheet with the sentence and its field while its note is still selected; with the selection moved,
  the sentence stands as the press's line for its note. A wrong password typed into the lock sheet refuses the typed one
  alone: the field is emptied and a password the session already holds stays.
- The editor's first line and the Preview's start at one top and left edge, in the same body font: neither view
  keeps an inset of its own.
- v1 edits Markdown as plain text; a Preview toggle renders the editor's text inline
  (AttributedString's inline parser) with `#`–`###` headings styled; lists and fences stay literal. A list row
  reads its title and second line the same way, through the same parser (`InlineMarkdown` in NotesSync): no `#`,
  `**`, `*` or backtick markers, a link by its text. The title is `Note.title(of:)`, the first trimmed line read that way
  (one that reads blank stays as written). The conflict copy quotes that name, and sync's messages the beginning of it
  (`mostShownOfATitle`).
- The Mac's editor is a plain text view, as `scrollableTextView()` makes one and NSTextView's own init does not: a paste
  brings characters alone, in the body font and the colour of the system's text. It differs from the system's text views
  in two things. Its undo history is its own and not the window's, so ⌘Z in the search field changes no note. The other
  is the next point's.
- Quotes and dashes stay as they are typed on the iPhone and on the Mac, whatever the system's settings say, as a curly
  quote or a long dash is another character in Markdown; the text replacements a person set up there are made in a note
  as anywhere, as each is that person's word.
- On iPhone a bar over the keyboard marks up what is selected (heading, bold, italic, code, link, list); its glyphs take
  the label colour, not the accent, as text-formatting glyphs do. Each button is a toggle: over what it has marked it
  takes its marks away, and where only a part is marked it marks all first. The characters of a mark are typed for
  themselves too (`5*3`), and those stay: two are a pair where they stand right beside the selection, as a press writes
  them, or where the first can but open, the second can but close and none is between them. In doubt a press writes its
  own marks, which a second press takes away. Italic takes no star that a pair of bold needs: over `one` in
  `***one** two*` its own pair goes, the first star and the last. For Code a run of backticks of any length is one mark,
  closed by the next run of that length, and a run of another length between them is text: a press in or over
  a span between two backticks on each side takes all four away, and where such a span is a part of what is selected,
  two stand round the whole. With runs of different lengths right beside the selection it is in doubt where one of them
  is a mark of another span, or where they stand inside one. Where the marks that a press wrote beside typed ones could be
  read as another pair, a second press writes more, as it takes nothing that may have been typed; an undo takes them. What was selected stays selected; after Link over a selection the address
  is, as it is typed next. List marks every line that the selection touches, Heading the one that it starts on, at the
  line's very start, as it makes a heading nowhere else; each finds its mark behind the other's. List writes its own
  behind the indentation, also where that stands behind a heading's mark, so a row keeps its depth when the heading goes.
  A caret beside a link is not in it. A link whose address was typed gives both back, the label and the address, as both
  are the person's words. Its brackets and parentheses are of one paragraph, which a blank line ends, as do a heading and
  the start of a list's row: one that stands in another is not the link's and stays. So a second press takes no link away that was
  written over several paragraphs, as it is none in Markdown; an undo does. An undo takes a press back as one step.
- Every password form (setup, unlock, the lock sheet, the locked note's prompt) hangs from the top of its screen
  and the leading edge of a 400 pt column, not centred: a failure line that appears or changes length stands under
  the button and moves nothing above it: not the prompt, the field the typing goes back to or the button. On iPhone
  the form scrolls: taller than the room over the keyboard at an accessibility size, it keeps its lines and scrolls to
  the field instead of squeezing the sentences into fewer lines.
  A form's first field takes the keyboard by itself once its screen or sheet has finished coming in, at once when
  nothing slides in: a field focused while its sheet slides in can leave the app standing still (`takesFirstFocus` in
  `app/Notes/FirstFocus.swift` says how). That order does not end the stall: on 2026-12-22 the app stood so on a simulator
  of the mini after a locked note was opened, the keyboard's `pushAutocorrections` and SwiftUI's AsyncRenderer each
  waiting for the other's lock (`testALeftLockedNoteAsksForThePasswordItWasLockedWithAndTheSessionKeepsItsOwn`).
- On iPhone every password form's submit is the prominent button (setup's "Create Password", unlock, the lock sheet, the
  locked note's prompt, Change Password); macOS keeps the plain buttons. A running submit shows its spinner inside the
  button in place of its label, and the form's red sentence stands under the button, so neither moves the button. The
  lock sheet's Cancel is disabled while the seal runs: the sheet closes by itself when the seal ends.
- A Lock press on a note this session has open that is no longer open by the time the press runs says nothing:
  the detail already shows the locked state.
  An edit before the press that the store refused does not keep the note open: its sentence stands under the locked
  note.

## Stages

Each stage ends with its gate passing, then a commit. Stage 1 is gated on a worker, 2 is done on boss with the file that a
worker built, 3–6 are gated on the mini.

The gate is `one-gate test --all`, the whole suite once for every change ready; where and when it runs, and what a builder
runs instead, is in AGENTS.md, "Gates". A deploy has a run of its own (2. Deploy, step 4), also of a commit that has
passed on both systems, as the file that is installed is kept where that run was. A format, build or rule
check that fails ends the gate at once. A test step that fails is named and the other test steps run, so one run shows
every failure; the last line names them all and no pass of the tree is recorded. A pass records the working copy's tree,
and a change whose tree is recorded is merged on that record.

1. **Server** (`server/`), a Swift package: `NotesStore` (the schema and queries, over OneSQLite), `NotesHTTP` (the
   routes, their answers and the log line), the executables `notes` and `notes-rehearsal`. The contract's tests are
   `server/Tests/AcceptanceTests`, one per rule of the contract above, over HTTP alone (`Support.swift` holds the
   harness and the fixtures); the store's unit tests are `server/Tests/NotesStoreTests`. Gate:
   `on-worker one-gate test`.
2. **Deploy**. Before the server is deployed the app's half of the Server contract is in the app, every device has that
   app, and the one from before is deleted there. The app from before asks under `/v1` too, so no 404 stops it. Each
   put of it is a 400, as it sends no `epoch`: it can neither set a password nor send a note, and it would go on trying.
   An install is these steps, in this order, on boss and as `newlix`, whom the service runs as:
   1. A pool for the database, where boss has none: the one it lay on, `rpool`, is gone with its dataset `rpool/db` (seen
      2026-12-22). Which disks a pool takes is the owner's choice, and the install waits for it. On the pool a dataset is
      made and mounted at `/srv/db`, and the NAS's hourly zrepl pull of it is set up (dotfiles
      `debian/boss/etc/zrepl/zrepl.yml` and `debian/nas/etc/zrepl/zrepl.yml`). The next step waits until `findmnt /srv/db`
      names the dataset: mounted later, it would cover the folder and the database made below, and the next start would
      find none.
   2. The folder of the database: `sudo install -d -o newlix /srv/db/notes`.
   3. `notes.service`, a unit (`User = newlix`) that leaves the standard output and the standard error both to the
      journal and names no file for either, is put into dotfiles `debian/boss/services/system/`, and a block for the
      host of `NOTES_SERVER_HOST` into dotfiles `debian/boss/Caddyfile`. Dotfiles' `debian/boss/setup.sh` applies that
      folder; how it is run, and whether Caddy reads its file anew by it, stands in that script and not here. In its
      `[Service]` the unit has `Restart=on-failure`, `RestartSec=5` and `RestartPreventExitStatus=90`. A fault that may pass, as a
      full disk, a lock that is held or an address that is taken, is so tried again until it has passed: without the five
      seconds systemd would give up after five quick failures (its `StartLimitBurst=` in `StartLimitIntervalSec=`). 90 is
      how the server ends where the database was refused, or was damaged or lost its files under it, or where its disk failed
      as the start read it (`statusOfARefusedDatabase`, EndStatus.swift, by which a test holds the number here; which error of
      OneSQLite's is which that library says, by `openAgain`): the next start would open what
      is at the path by then, which can be another file, and what is written into that can cost rows that could still be
      saved. A person takes the steps of its line first. It keeps systemd alone from it, and `scripts/deploy.sh` keeps
      itself: `systemctl start` and `systemctl restart`, and the next start of the machine, start the server all the same. The unit
      is enabled and not started: the database comes with step 5, and the program it starts with step 6. It is done once
      - `systemctl is-enabled notes` prints `enabled`;
      - `systemctl is-active notes` prints `inactive`. Where it prints anything else, as `failed`, or `activating` between
        two tries of a unit with a `Restart=`, something started it before its time, which did no harm:
        `sudo systemctl stop notes`, then `sudo systemctl reset-failed notes`, and it prints `inactive`;
      - `curl -sS -o /dev/null -w '%{http_code}\n' https://notes.example.com/healthz`, with the real host in its place, prints
        `502`: Caddy has read the block, and no server is behind it yet.
   4. In the checkout of this repository, at the commit of main to deploy and with nothing uncommitted:
      `on-worker --on worker1 one-gate test --all`. It keeps the file that steps 5 and 6 take, for that commit and on that
      worker alone, so the checkout stays at that commit until step 6 is done, both steps name the same worker, and a pass
      of GitHub's or of another machine's does not do. worker2 does as well, named in all three.
   5. In the same checkout the database is made, with the file that step 6 installs, as no start makes one:
      `(folder=; trap 'rm -rf "$folder"' EXIT; trap 'exit 1' HUP INT TERM; folder=$(mktemp -d) && scripts/fetch-release.sh worker1 "$folder" && "$folder/notes" make-new-database)`.
      It ends with status 0 once the database is made. After any other status something may be at its path all the same, as
      where an interrupt came late or the disk was full once the file was opened. Once what the lines above name is
      mended, the line is run again: where nothing is there it makes the database, and where something is, it changes
      nothing, and says so and what to do with it. The temporary folder is gone however the line ends, but by a SIGKILL
      or a SIGQUIT.
   6. In the same checkout: `scripts/deploy.sh worker1`. Its last line says that the commit is deployed, or at which step
      it failed.
   7. Gate: from the mini, `curl -fsS https://notes.example.com/healthz`, with the real host in its place, prints `ok`, and
      `systemctl is-active notes` on boss prints `active`.

   A later deploy is steps 4 and 6 alone. `scripts/deploy.sh` ends no server that alone may have the last saves: before it
   installs anything it looks whether the three files at the database's path are the ones that the server's process has open,
   and whether the database has bytes, and asks the server's `/healthz`, once. Where one is not, or the answer is no 200, or it
   cannot tell, it changes nothing and says which steps come first. Where no server runs and the last one ended with the status
   90, it changes nothing either, until the steps of that server's last line are taken and `sudo systemctl reset-failed notes`
   is run after them. It stops the server and starts the new one as two steps: where the old one ends with 90, as a file was
   lost since the look, the new one is installed and not started, and the last line says so. A server that was ended by a
   SIGKILL, as at the end of the steps below, holds no deploy back. A start whose database is refused says why and ends
   (Schema). Its line is read whole, and the steps it links to are taken in their order before anything is started again, ended or moved;
   `make-new-database` is no way out of that: it is run only where no database of notes was ever at the path, or where the
   steps linked, taken to their end, say to make a new, empty one.

   What is deployed is the very file that the gate tested: the step `release` of `one-gate.json` builds it, a static binary
   (the Swift runtime linked in) stamped with its commit, and `release-tests` runs that file on trial. The build names no
   processor, so it is for any x86-64 one: a worker's is Intel's, boss's is AMD's. `scripts/fetch-release.sh` has
   `one-gate shipped` give the file on the worker, brings it to boss and compares its sha256 on both. `scripts/deploy.sh`
   takes it by that script, installs it as `~/.local/bin/notes`, stops `notes.service` and starts it, and fails
   where the server does not answer with a 200 or its `listening` line names another commit. Since 2026-12-14 nothing is
   installed (the owner had it removed).

   **A database that goes back**, a restore from the NAS's snapshots once there are some again, is put in place by hand.
   Whoever does it can read the snapshot on the NAS and write into `/srv/db/notes` on boss; how the files get from the one
   to the other is as the machines allow by then.

   The steps are for a database that is where it belongs, sound, and to be replaced, as after a deletion by mistake. Where
   its file, its log or its `-shm` file is gone, moved, replaced, emptied or damaged, a server that still runs may be the only
   place that has the last saves: it is not stopped, and nothing is moved, before the steps of OneSQLite's README for the case
   are taken (https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database for a server that runs, and those that
   a refused start's line links to). They differ by what was lost and by what has opened the path since, and say when a copy
   goes back and what of the lost database is kept; steps 2 to 5 here say how it is copied and what is done after. What the
   server answers meanwhile:
   - The file, the log or the `-shm` file is gone, or another is in its place, or the file is empty: no save, no deletion and
     no keyring is confirmed. Each is a 500 (Schema), the devices keep what they have not sent and say that the server had a
     problem, and `/healthz` is a 500. The line of each in the journal says what was lost and links to the steps.
   - Reads go on with 200, from the files that the server has open. Of an emptied file a read is a 500 where it needs a page
     that is neither in the log nor in the server's memory.
   - The file is back at its path, whichever of these it was: saves stay refused and `/healthz` stays a 500 until the server
     ends. Another program can have opened the path meanwhile, and can write the log, which both have, into its own file: what is
     saved then would be lost, and `PRAGMA integrity_check` would say `ok`. By the README too what a running program writes after
     such a return is lost ("A file that was replaced during the open"). So where the steps find that nothing was lost, as where
     the folder was shut to the server for a time, the server is ended and started again before it takes a save.
   - A read or a write has met a damaged file: every later save is refused in the same way, also one that would not fail
     itself, and `/healthz` is a 500.
   - Not seen are a log that was emptied, and a file or a log that was cut or written over in its place, as by `cp`: saves are
     confirmed and `/healthz` is `ok`, until a read or a write meets the damage.
   - Not seen either is a file that was lost and is back within the second between two looks. And a file that is lost between a
     write's look and its commit is seen by the next look alone: that one save was confirmed, and is in what the server has open.

   The last saves are taken out before the server is ended. It has no command that gives them: on Linux the files that it has
   open are taken out by `/proc`, as the README's steps say. The README also has a running program give its rows by reads, first
   those that its writing connection alone has, then each reader's, and the server has no way to do those reads. `GET
   /v1/changes` and `GET /v1/keyring` are none. They are answered by one of its readers, and lack `revisions` and the notes' own
   numbers. They give all else only where the file was moved or deleted and no other file was at the path since. Of an emptied
   file one page that is missing fails the whole answer; of a file that was written over they can give older rows, with no error;
   and rows that the writing connection alone has are in no answer. Where a copy is made by OneSQLite's `writeCopy(to:)` after a
   file was lost, the rows are read first, as the copy can lack rows without an error. That is so where another file was put at
   the path, and also where the log or the `-shm` file was lost while the database's own file still stood there and another
   program opened it since. What the copy is good for in each case is in that section of the README.

   Those steps can end the server by `sudo kill -KILL <pid>`, which is an unclean end, and after one systemd starts the unit again
   by its `Restart=on-failure`: the new server would open what is at the path by then. So before the first of the steps this is
   run on boss: `printf '[Service]\nRestart=no\n' | sudo systemctl edit --stdin --drop-in=ended-by-hand.conf notes`, and
   `systemctl show --property Restart notes` is to print `Restart=no`. It ends nothing and starts nothing. `systemctl stop` is no
   way to it, as it ends the server at once. Once the steps are taken to their end, this takes it back, before the server is
   started: `sudo rm /etc/systemd/system/notes.service.d/ended-by-hand.conf && sudo systemctl daemon-reload`, and
   `systemctl show --property Restart notes` is to print `Restart=on-failure`. Meanwhile no deploy is run, nothing starts the
   unit by hand, and the machine is not started anew, as each starts the server all the same. These commands were not tried:
   they are from the manuals of systemd 257, systemd.service(5), where `Restart=` says that with `no` "the service will not be
   restarted", and systemctl(1), where `edit` says that "after the editing is finished, configuration is reloaded".

   A server that is told to end all the same, by `systemctl stop` or as the machine shuts down, closes its database only where
   all is well: OneSQLite's close looks once more, and refuses where a file is lost, where a call met a damaged one, or where the
   system does not say whether one is lost. The server does not ask it again then, as nobody waits for a second look. Nor does it
   ask at all where a file was lost before and is back, which that look does not tell. In each of these it ends without closing
   its database, with the status 90 and a line `serve:` that says what was met: what lies at the path stays byte for byte as it
   was, and the next open reads the log that is beside its file. A file that was deleted is gone with that end.
   1. On boss the service is stopped, `sudo systemctl stop notes`. `notes.db`, `notes.db-wal`, `notes.db-shm` and
      `notes.db-journal`, those that stand in `/srv/db/notes`, are moved into a new folder, each under the name it has:
      SQLite finds a `-wal` by its database's name alone, and leaves it out without a word where the names part. The new
      folder is outside `/srv/db/notes`: inside it, under a name that begins with `notes.db`, it would end step 3's
      `sha256sum notes.db*` with an error on a good copy.
   2. On the NAS, in the snapshot's folder of the database, `sha256sum notes.db*` is run, and every file it names is
      copied into `/srv/db/notes` on boss: the last saves may be in the `-wal` alone. The copies belong to `newlix` and
      can be written by them, as the files of a snapshot may not be: the server refuses a database it cannot write.
   3. On boss, before anything opens the copy, `sha256sum notes.db*` in `/srv/db/notes` gives the same names and the same
      sums. Where it does not, every file of the copy is deleted there, and steps 2 and 3 are done again: a `-wal` left
      from one copy would be read into the next. Nothing less than the sums will do: a file with 60 pages of zeros in it
      can still give the counts of its rows (tried 2026-12-23). What opens the copy, `sqlite3` too, may change its files,
      and beside an empty file `sqlite3` deletes the log: it is opened only after the look of Records, "Note writes".
   4. On boss the service is started and the lines of this start are read:
      `now=$(date '+%F %T'); sudo systemctl start notes; sleep 15; journalctl -u notes --since "$now" -g 'opened the database|listening|serve:'`.
      A server that listens has found the copy, and its `opened the database` line says how many living notes the copy
      holds and whether it has a keyring. A line `serve:` says why the server did not start. The 15 seconds are for the ten
      the store waits for a lock another process holds. Where neither `listening` nor `serve:` is there, all of this
      start's lines are read, `journalctl -u notes --since "$now"`, until one of the two is, or systemd's own
      `notes.service: Main process exited`.
   5. The folder of step 1 stays until every device has synced, as the devices bring the later saves back themselves,
      and may have typed on from them. What is left is each save of a device that is gone, and each note deleted since
      the copy, whichever devices are there: no device brings a deletion back ("What a restore takes back"). The folder
      may go once all of it that is to come back is back.
      - What is in the folder alone is told by the two `notes` tables: a row whose `versions` the server's row does not
        cover (Versions), or that the server has not. `revisions` does not tell, as it has no `versions` and a text is
        sealed anew at each push: a save that a device brought back, and typed on from, stands there like one that is
        lost, and put back it would replace the newer text.
      - It comes back through the server, by a `PUT` of the folder row's content, its blob or `deleted` true and a null
        blob. `same_as_base` is false, which makes it a new version, though the contract's words for true, "put back
        because the server lost it", read as this case: the put stands on both rows' `versions`, and true would give the
        text the name of a version that nobody saved. `base` is both rows' `versions` joined, for each epoch the higher
        number: with the server's alone the note would still count as in the folder alone, and be put again over what
        was typed since. Where neither row covers the other, the text that stands is read in the app first, and copied
        into a note of its own where it is to stay, as the put replaces it on every device.
      - Nothing is put from a folder whose keyring has another `keyID` than the server's, or that has no keyring: a blob
        sealed under another master key ends each device's sync. The put's `epoch` is that of the answer in which the
        server's `keyID` was read.
      - No command for this is kept here, as none would be run before the day it is needed. It is written then, looks at
        each file before it opens it, as that of Records, "Note writes", does, and is tried on copies of both files first.

   What the devices then find is said in the Server contract, "What a restore takes back".
3. **NotesCore crypto**. Tests in `NotesCore/Tests/NotesCryptoTests`.
4. **NotesCore store and sync**. `NotesAPI` takes its base URL as a parameter. The fake `NotesAPI` that applies the
   server contract above lives in `NotesCore/Tests/NotesSyncTestSupport`; acceptance tests (entry points only) in
   `NotesCore/Tests/NotesSyncAcceptanceTests`, unit tests in `NotesCore/Tests/NotesSyncTests`. End-to-end test
   (`NOTES_E2E=worker1`; the ordinary gate stays hermetic), in `NotesSyncAcceptanceTests/EndToEndTests.swift`: it builds
   `notes-rehearsal` of its own checkout over ssh on the machine named so, starts it (a port the system picks, a database
   in its own directory) and runs two `Sync` instances with separate stores against it. The server is ended there as
   well, its database copied, served and written on, put back and served again, and the two devices go on.
5. **App**. xcodegen project, one app target per platform (`Notes` on macOS, `Notes_iOS` on iOS), one scheme per
   platform. Each run of the iOS tests has a simulator of its own, which the gate makes and deletes.
   Unit tests in `app/NotesTests`, those of what the Mac's code alone does in `app/NotesMacTests`, UI tests in
   `app/UITests`. No test asks the real server: a UI test starts the app with the fake one, and the app the unit tests
   are loaded into opens no store and makes no API client (`app/Notes/DebugLaunch.swift`). The unit tests run beside
   each other in one process, and the UI tests, which share the simulator's screen, one after another:
   `app/Notes-iOS.xctestplan` says so, and the gate's check `test-plan` holds it, and that the iOS scheme runs that plan
   alone and the plan names every iOS test target.
   Of the tests that open a store only so many run at once as the files a process may hold open allow (`Places` in
   `NotesCore/Tests/NotesSyncTestSupport/TemporaryFolder.swift`).
   The model takes what runs its waits (`RunAfter`), the clock by which it says how long it waited (`TimeGoneBy`) and what
   stands before its derivations from its maker, so that a unit test ends the first, sets the second and holds the third
   itself, by no clock of the system's. A test that reaches the store's file from outside the
   store does so through OneSQLite too (a file an earlier build left, a trigger that refuses a write): the unit-test
   bundle links it, at the release `project.yml` names, the one `Package.swift` names.
   The gate's part `app` (`one-gate.json`), on macOS, builds the app for both platforms and its iOS tests, then runs
   NotesCore's tests, those of `app/NotesMacTests`, a build of both apps in the Release configuration, which is refused
   when it holds what only a UI test is to reach (its flags, the fake server, the password set up for it) or goes
   through without its server's host, the iOS unit tests and the iOS UI tests, each a step of its own. The Mac's tests
   are run by `swift test`, in a process that is no app: their windows are made and never shown, and their Keychain item
   is in memory, as an item of the system's would be in the login keychain of whoever is signed in. The macOS UI tests
   stay out, for the reason in AGENTS.md.
6. **Real devices**. On the iPhone SE (2nd gen): unlock with the password takes under 2 s; if not, report the measured
   time to the user before changing iterations. Airplane mode: create and edit notes, reconnect, they appear on the
   Mac. Record the observed times in the stage's commit message.

## Records

What is kept, and the query that reads it. The server's log is the journal alone, that of the unit `notes`: it writes to
its two standard streams and to no file. How long the journal keeps a line, by time and by size, is a setting of boss's, in
dotfiles.

- Requests (when the server is installed; it is not, since 2026-12-14): the server logs one line per request to the
  `notes` unit's journal: method, path, status, duration in ms, the client's address (caddy's `X-Forwarded-For`), and
  for a 4xx or 5xx the reason the client was sent (for a note's 409, the epochs of the row in which `base` has a lower
  number or none, each with both numbers, at most four of them and then how many more there are, and nothing else of
  `base`; for the keyring's, the `base_version` sent and the stored version; for a 412 the epoch sent and this start's:
  a `listening` line names this start's, and the one sent where a start of this unit still in the journal made it; for a
  404 `no such path` and for a 405 the methods the path takes, as the line has the method and the path already). A store
  failure's cause is its own line before it, in the same journal; that of a row which cannot be read names the note's id
  and the column, as one such row makes every page it is on a 500, for every device. Such a row was written by hand, and
  a text of it is no UTF-8 or `versions` has another form: the database refuses a value of another type than its
  column's. The line may quote a name or a number of `versions`.
  `ssh boss journalctl -u notes --since -7d`
- Lost files: `watch the database's files:`, once for each thing that the look of each second finds, and `write note:`,
  `write keyring:` or `look at the database's files:`, the last for a `GET /healthz`, each time, with which file is lost, or
  what failed, and the steps to take before the server is ended.
  `ssh boss "journalctl -u notes -g 'do not stop, restart or end it'"`
- Too many connections: `open connections:` with the number, a warning, each time as many are open as the server serves
  at once. `ssh boss "journalctl -u notes -g 'open connections:'"`
- A stop that took its longest time: `the run was cancelled with requests unanswered`, a warning, and for a body that
  had not come whole its request's own line, a 400. `CancellationError()` after `write note:`, `write keyring:`,
  `read changes:` or `read keyring:`, with its request's 500, is what still waited by then, for another save or for a
  lock: it was not made, and is no fault of the store. A save that had the lock runs to its end, and its request's line
  comes after that time with what came of it, mostly a 200, though its client never got the answer.
  `ssh boss "journalctl -u notes -g 'the run was cancelled'"`
- Starts and stops: a start logs `opened the database at`, with the path, how many living notes it holds and whether it has
  a keyring, then `epoch <epoch> listening on`, by which the rows' `versions` and the line of a refused put tell which start
  saved a text. A start that failed has `serve:` with the reason, after the `opened the database at` line where it came that
  far. A stop's last line is `stopped after`, with how long the server ran, once its database is closed, or `serve:` with
  `did not close its database`, where its files were lost under it or it is damaged; a run with neither
  `serve:` nor `stopped after` was killed or crashed.
  `ssh boss "journalctl -u notes -g 'opened the database|epoch [0-9a-f]+ listening|serve:|stopped after'"`
- Note writes: every write's row in `revisions`, `created_at` in unix ms.
  `ssh boss 'f=/srv/db/notes/notes.db; if test -f "$f" && test -r "$f" && test $(wc -c < "$f") -gt 1; then sqlite3 -readonly "$f" "select note_id,save_number,deleted,created_at,length(blob) from revisions order by created_at"; else echo "$f was not opened: it is not there, is empty, or is not to be read by this user. Look which with sudo ls -l. Where it is not there or empty, end no server and open it with nothing before the steps of PLAN.md, A database that goes back, are taken" >&2; exit 1; fi'`
  It looks at the file before it opens it, and so does whatever else opens the server's database, or a copy of it, with
  `sqlite3`: beside an empty file `sqlite3` deletes the log, by `-readonly` and `mode=ro` too, and with it the rows that the log
  alone has (tried 2026-12-28 with 3.54.0). By `immutable=1` it reads no log, and gives older rows with no error. OneSQLite's
  README has the look as a function of the shell, `readDatabase`.
- The running build: the server says the revision it was built from when it starts, in its `listening` line
  (`ssh boss "journalctl -u notes -g 'built from'"`).
- Gate passes: the full run on each system (AGENTS.md, "Gates") writes a git note of its pass on the commit and pushes it
  (`refs/notes/gate/linux` and `refs/notes/gate/macos`). `one-gate passed [<commit>]` refuses until both are there. A run
  that failed on GitHub writes `refs/notes/gate-failed` instead, with the run's address and the end of what it printed:
  `gh run list --workflow gate`.
- The iOS test runs' output: of a run that failed, what xcodebuild printed and the run's `.xcresult`, its screenshots
  with it, in `~/.cache/one-gate/failures` on the mini, for some days. The tests that took longest in the newest whole
  run: `one-gate times`. The gate takes the app's stacks (`sample`) when it ends a run that printed nothing for ten
  minutes or came to the step's bound. Of a test that failed as the app's main thread was busy, XCTest itself puts a
  spindump, every thread's stacks, among the test's attachments in the `.xcresult`: `xcrun xcresulttool export
  attachments --path <the .xcresult> --output-path <folder>`.
- Deploys: `scripts/deploy.sh` appends a row to `~/.local/state/notes/deploys.tsv` on boss however it ends, but by a
  SIGKILL. The first lines of `scripts/deploy.sh` say the columns, among them the step it had reached and whether the new
  file was in place by then. `ssh boss cat .local/state/notes/deploys.tsv`
- What a line may hold: no line of a log, no print and no message of a stop is to hold a password, a key, a note's text
  or title, or a blob.
  - In the app and NotesCore a line, and what the program says as it stops itself, is a `LogLine`
    (`app/NotesCore/Sources/NotesLog/LogLine.swift`), which `Log` and `stopTheProgram` take. It takes the program's own
    words and the values that its overloads of `appendInterpolation` name, and no `String` and no `Data` by itself: so
    the types keep such a secret out where a value is written into a line. An error whose type is an `ErrorForTheLog`
    gives its own line, a `LogLine` as any other (`lineInTheLog`), so a text that it carries does not come into one by
    itself; any other error is in a line by its type, domain and code alone. What the types do not keep is what an
    overload shows that is given a text: `id:`, `epoch:` and `kdf:` show one of their form and of any other its length,
    `lengthOf:` the length alone, `textOfTheServer:` the first characters of a text that the server sent, which is sent
    no password and nothing unsealed, and OneSQLite's errors are quoted by the package's own words. That these hold no
    secret is kept by whoever writes, changes or calls the overload, with the comment beside it
    (`LogLineTests`: of a value that a row held, OneSQLite's words name the kind).
  - In the app's shipped code a type of its own or of NotesCore's that holds a password, a note's text or title, or a
    blob itself is `NotShown`, so that a description, a debug description or a `dump` of it, or of what it is in, shows its
    type's name and nothing that it holds. The views and the editor are not: they hold what is typed and shown as a
    `String`, and a password is a `Password`, which is `NotShown`, from where it leaves the field it was typed into. A
    type that holds a key is `NotShown`, or holds it as CryptoKit's `SymmetricKey`, which shows nothing of the key
    (`NotShownTests`). That a type which holds one of these is `NotShown` is kept by whoever writes it: nothing refuses
    one that is not. In the Debug builds the fake server's state is, and `ServerStandIn`, which has the rows in it, is
    not.
  - Two checks of `one-gate.json` read those sources. `the-log-takes-log-lines-alone` refuses the ways to a log, a
    print or a stop that its pattern names: the system's logs, signposts and `syslog`, what writes to the standard
    output or error, by a descriptor's number too, `print` and `dump`, handed on as a function too, the stops, an
    `NSException` that the source makes, and `Dictionary(uniqueKeysWithValues:)`, whose stop names the key. It sees no
    other: not a write to a descriptor that a variable holds, nor what Swift or a framework says by itself as it stops
    the app.
    `what-a-log-line-takes-is-listed` refuses a new overload outside the files it names.
  - The server is sent notes and keys sealed alone, and no password. Of a request's body its lines hold the names, the
    numbers and the epochs that a refusal names, and, where a body is refused for more than ASCII, the place of the one
    byte or `\u` escape that was found, and the byte's value (`refusalOfMoreThanASCII`). Its check,
    `the-servers-log-describes-errors-alone`, refuses a print, and a value described whole that is no error nor an
    error's type; it does not see a value written into a line by itself, as `\(put)`.
- Device: the app logs to the unified log, subsystem `com.newlix.notesapp`. Category `sync`: one line per sync run (its
  end with the cause: which keyring a server without this device's notes has, the API error with its HTTP status, an
  answer that the contract rules out with the versions or the points that show it, a server started since the run read
  its keyring, `serverStartedAgain`, an undecryptable row's id and versions; its time in ms; notes pushed and rows
  pulled), a note the server refused, a conflict copy a sync wrote.
  `session`: each failure of setup, unlock, the keyring read and check, a password change and a lock, a put of the
  keyring that wrote nothing as the server was started since its read, an open that did not open, by the
  name of its end alone, a lost session.
  `store`: each store refusal with the store's error (a value a row holds is left out), a conflict copy an edit wrote or
  a note it brought back (Editing), an edit that was not written, with why, a Lock press that found its note locked by
  another device and the copy it locked, if any, or that it did not lock the copy (the failures of a lock themselves go
  to `session`), and each call that did not take the removed texts out of the store's files, with what held them,
  and each close of the store that was refused, with why.
  `keychain`: a failed read or write with its OSStatus.
  The system cuts a line that is longer than about a thousand bytes (a line of 1,349 bytes came back with 1,020, measured
  2026-12-26 on macOS 27.3), so the app writes such a line in parts, each of which says which of how many it is
  (`LogLine.mostBytesOfAPart`).
  `log show --last 1d --predicate 'subsystem == "com.newlix.notesapp"'` (on iOS, from a sysdiagnose or Console with the
  device connected).

## Out of v1

Images and attachments, rendered Markdown lists and fences, master-key rotation, sharing, a web client, Face ID
app lock.
