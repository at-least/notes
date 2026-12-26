import CryptoKit
import Foundation
import NotesAPI
import NotesLog
import NotesSyncTestSupport
import OneSQLite
import Testing

@testable import NotesSync

/// A server whose page is reckoned from the point it is asked from.
private actor PagesAsReckoned: NotesAPI {
  private let keyringBlob: Data
  private let page: @Sendable (_ since: Int) throws -> ChangesResponse
  private(set) var asked = 0

  init(key: SymmetricKey, page: @escaping @Sendable (_ since: Int) throws -> ChangesResponse) throws
  {
    keyringBlob = try makeKeyringData(key: key)
    self.page = page
  }

  func changes(since: Int) async throws -> ChangesResponse {
    asked += 1
    return try page(since)
  }
  func keyring() async throws -> KeyringRead {
    KeyringRead(epoch: "e1", keyring: .present(KeyringResponse(version: 1, blob: keyringBlob)))
  }
  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome { throw NotesAPIError.network }
  func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
    -> PutKeyringOutcome
  { throw NotesAPIError.network }
}

private func run(
  on store: LocalStore, _ page: @escaping @Sendable (_ since: Int) throws -> ChangesResponse
) async throws -> (run: SyncRun, asked: Int) {
  let key = SymmetricKey(size: .bits256)
  let api = try PagesAsReckoned(key: key, page: page)
  let sync = Sync(
    store: store, api: api, locale: Locale(identifier: "en_US"),
    calendar: Calendar(identifier: .gregorian), now: { 1 }, masterKey: { key })
  return (await sync.run(after: Refusals()), await api.asked)
}

/// Each goes on to another point, so only the rows it lacks tell it from a right one. After ten it says that it was the
/// last, for a sync that would follow it for ever.
@Test(.temporaryFolder) func aPageOfNoRowsThatGoesOnEndsTheSync() async throws {
  let store = try await openStore(at: tempStoreURL("no-rows"))
  let (run, asked) = try await run(on: store) {
    ChangesResponse(epoch: "e1", notes: [], next: $0 + 1, hasMore: $0 < 10)
  }
  #expect(run.end == .serverProblem)
  #expect(asked == 1)
  let line = "a page of 0 rows asked from 0 that ends at 1, with more to come"
  #expect(
    run.lines.last?.text.hasPrefix("sync ended serverProblem on \(line)") == true, "\(run.lines)")
  #expect(try await store.pullPoint() == nil)
}

/// What stands between the two points would never be asked for.
@Test(arguments: [true, false])
func aPageOfNoRowsEndsWhereItWasAskedFrom(hasMore: Bool) {
  let point = PullPoint(resume: 5, epoch: "e1", isWalking: false)
  func plan(_ next: Int, _ hasMore: Bool) -> PagePlan {
    SyncDecisions.plan(
      for: ChangesResponse(epoch: "e1", notes: [], next: next, hasMore: hasMore), since: 5,
      point: point)
  }
  #expect(plan(6, hasMore) == .doesNotGoOn)
  #expect(plan(5, true) == .doesNotGoOn)
  #expect(plan(5, false) == .apply(nil))
}

/// Each page is right by itself: a deleted note that is not here, which no key has to open. It says that it was the last past
/// twice the most, for a sync that would follow it for ever.
@Test(.temporaryFolder) func aPullWhosePagesHaveNoEndStopsAtTheMostAndTheNextGoesOnFromThere()
  async throws
{
  let store = try await openStore(at: tempStoreURL("no-end"))
  let most = Sync.mostPagesOfARun
  let pages: @Sendable (Int) throws -> ChangesResponse = { since in
    ChangesResponse(
      epoch: "e1",
      notes: [
        NoteRow(
          id: testID(), versions: try saved(["e1": since + 1]), content: .deleted, updatedAt: 1)
      ], next: since + 1, hasMore: since < 2 * most)
  }

  let (first, asked) = try await run(on: store, pages)
  #expect(first.end == .serverProblem)
  #expect(asked == most)
  let line = "a pull of \(most) pages from 0 to \(most), with more to come"
  #expect(
    first.lines.last?.text.hasPrefix("sync ended serverProblem on \(line)") == true,
    "\(first.lines)")
  #expect(
    try await store.pullPoint() == PullPoint(resume: most, epoch: "e1", isWalking: true),
    "what the pull took is to stay taken")

  let (_, askedAfter) = try await run(on: store, pages)
  #expect(askedAfter == most)
  #expect(
    try await store.pullPoint() == PullPoint(resume: 2 * most, epoch: "e1", isWalking: true),
    "the next pull did not go on from where the first stopped")
}

private func withState(_ path: URL, _ statement: SQL) async throws {
  try await withFile(path, file: .mustExist) { db in
    try await db.write { tx in try tx.execute(statement) }
  }
}

/// Taken as none, the point would have the whole server walked again at each sync, and nothing would say why.
@Test(
  .temporaryFolder,
  arguments: [
    ("resume", "12x", "a whole number from 0"), ("resume", "", "a whole number from 0"),
    ("resume", "-3", "a whole number from 0"), ("resume", "+3", "a whole number from 0"),
    ("resume", "9223372036854775808", "a whole number from 0"),
    ("epoch", "E1", "an epoch, 1 to 32 characters of a-z and 0-9"),
    ("epoch", "", "an epoch, 1 to 32 characters of a-z and 0-9"),
    ("resync", "2", "0 or 1"),
  ])
func aDamagedResumePointIsAnErrorThatNamesItsRowAndTheLengthOfWhatItHeld(
  row: StaticString, held: String, wanted: LogLine
) async throws {
  let path = try tempStoreURL("damaged")
  let store = try await openStore(at: path)
  try await store.writePullPage(naming: [], resume: 3, epoch: "e1", walk: nil) { _ in [] }
  try await withState(path, "UPDATE sync_state SET value = \(held) WHERE key = \(row.description)")

  await #expect(
    throws: LocalStoreError.damagedPullPoint(
      row: "\(row)", found: "\(lengthOf: held)", wanted: wanted)
  ) { try await store.pullPoint() }
}

/// `row` is the first of the missing ones, in the order they are read.
@Test(
  .temporaryFolder,
  arguments: [
    ("resume", ["resume"]), ("epoch", ["epoch"]), ("resync", ["resync"]),
    ("resume", ["resume", "epoch"]), ("resume", ["resume", "resync"]),
    ("epoch", ["epoch", "resync"]),
  ] as [(StaticString, [String])])
func aResumePointThatLacksAnyOfItsRowsIsAnErrorThatNamesOne(row: StaticString, missing: [String])
  async throws
{
  let path = try tempStoreURL("lacking")
  let store = try await openStore(at: path)
  #expect(try await store.pullPoint() == nil)
  try await store.writePullPage(naming: [], resume: 3, epoch: "e1", walk: nil) { _ in [] }
  try await withState(path, "DELETE FROM sync_state WHERE key IN (\(missing))")

  let error = await #expect(throws: LocalStoreError.self) { try await store.pullPoint() }
  guard case .damagedPullPoint("\(row)", found: "nothing", _) = error else {
    Issue.record("the point that lacks \(missing) ended as \(String(describing: error))")
    return
  }
}

/// The error says how the point is mended, so that is done here as it says.
@Test(.temporaryFolder) func aSyncOnADamagedResumePointSaysItInTheLogAndGoesOnOnceItIsMended()
  async throws
{
  let path = try tempStoreURL("mended")
  let store = try await openStore(at: path)
  let last: @Sendable (Int) -> ChangesResponse = { _ in
    ChangesResponse(epoch: "e1", notes: [], next: 0, hasMore: false)
  }
  #expect(try await run(on: store, last).run.end == nil)
  let long = String(repeating: "9", count: 100)
  try await withState(path, "UPDATE sync_state SET value = \(long) WHERE key = 'resume'")

  let (damaged, asked) = try await run(on: store, last)
  #expect(damaged.end == .cantSync)
  #expect(asked == 0)
  let found = "holds a text of 100 bytes in its row resume"
  #expect(damaged.lines.last?.text.contains(found) == true, "\(damaged.lines)")
  #expect(
    damaged.lines.last?.text.contains(
      "DELETE FROM sync_state WHERE key IN ('resume', 'epoch', 'resync')") == true)

  try await withState(
    path, "DELETE FROM sync_state WHERE key IN ('resume', 'epoch', 'resync')")
  #expect(try await run(on: store, last).run.end == nil)
}
