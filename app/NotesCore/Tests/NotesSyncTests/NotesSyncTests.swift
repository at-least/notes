import CryptoKit
import Foundation
import NotesSyncTestSupport
import OneSQLite
import Synchronization
import Testing

@testable import NotesAPI
@testable import NotesCrypto
@testable import NotesSync

private let key = NotesCrypto.makeMasterKey()
private let serverID = "server-id"
private let lockPassword = "lock password 12"

private func sealed(_ text: String, id: String = serverID, under key: SymmetricKey = key) throws
  -> Data
{
  try NotesCrypto.encryptNote(text, id: id, key: key)
}

private func makeNote(
  id: String = serverID, body: Body = .text("local"), base: Int = 2, dirty: Bool = true,
  revision: Int = 7
) -> Note {
  Note(id: id, body: body, updatedAt: 100, base: base, isDirty: dirty, revision: revision)
}

private func row(version: Int, content: NoteContent, updatedAt: Int = 55) -> NoteRow {
  NoteRow(id: serverID, version: version, content: content, updatedAt: updatedAt)
}

private func push(_ note: Note, gets outcome: PutNoteOutcome) throws -> NoteWrite {
  try SyncDecisions.pushWrite(
    local: note, outcome: outcome, key: key, timeZone: .gmt, newID: { "copy" })
}

@Test func anAcceptedUploadMovesANoteTheAppWroteMeanwhileOntoTheNewVersion() {
  let sent = makeNote(base: 2)
  #expect(
    SyncDecisions.acceptedOverAppWrite(
      sent: sent, current: makeNote(body: .text("typed"), base: 2), version: 3)
      == .moveOnto(base: 3))
  #expect(
    SyncDecisions.acceptedOverAppWrite(sent: sent, current: makeNote(base: 1), version: 3) == nil)
}

@Test func anAcceptedFirstUploadOfANoteDeletedMeanwhileLeavesADeleteWaitingOnTheNewVersion() {
  #expect(
    SyncDecisions.acceptedOverAppWrite(sent: makeNote(base: 0), current: nil, version: 1)
      == .deleteWaiting(base: 1, editedAt: 100))
  #expect(
    SyncDecisions.acceptedOverAppWrite(sent: makeNote(base: 2), current: nil, version: 3) == nil)
}

@Test func anAppliedUploadCleansALivingNoteAndRemovesATombstone() throws {
  #expect(try push(makeNote(), gets: .applied(version: 3)).edit == .stand(base: 3))
  #expect(try push(makeNote(body: .deleted), gets: .applied(version: 3)).edit == .remove)
}

@Test func aConflictAgainstNoRowRebasesOntoZero() throws {
  #expect(try push(makeNote(), gets: .conflict(current: nil)).edit == .rebase(base: 0))
  #expect(
    try push(makeNote(body: .deleted), gets: .conflict(current: nil)).edit == .rebase(base: 0))
}

@Test func anOlderServerRowRebasesTheNoteOntoItsVersion() throws {
  let serverText = try sealed("server")
  #expect(
    try push(makeNote(), gets: .conflict(current: row(version: 1, content: .live(serverText)))).edit
      == .rebase(base: 1))
  #expect(
    try push(makeNote(), gets: .conflict(current: row(version: 1, content: .deleted))).edit
      == .rebase(base: 1))
  #expect(
    try push(
      makeNote(body: .deleted),
      gets: .conflict(current: row(version: 1, content: .live(serverText)))
    ).edit
      == .rebase(base: 1))
}

@Test func aDeletedServerRowAtTheSentVersionRemovesATombstoneAndRebasesALivingNote() throws {
  #expect(
    try push(makeNote(), gets: .conflict(current: row(version: 2, content: .deleted))).edit
      == .rebase(base: 2))
  #expect(
    try push(makeNote(body: .deleted), gets: .conflict(current: row(version: 2, content: .deleted)))
      .edit == .remove)
}

@Test func aLockedServerBlobIsAcceptedAsTheDevicesOwnUploadOnlyWhenTheNoteHoldsThatBlob() throws {
  let held = Data([2, 9, 9])
  let elsewhere = Data([2, 8, 8])
  let local = makeNote(body: .locked(held))
  #expect(
    try push(local, gets: .conflict(current: row(version: 2, content: .live(held)))).edit
      == .stand(base: 2))
  #expect(
    try push(local, gets: .conflict(current: row(version: 2, content: .live(elsewhere)))).edit
      == .rebase(base: 2))
}

@Test func aLockedNoteRebasesOnAPlainServerRowWithoutOpeningItOrCopying() throws {
  let unreadable = try sealed("server", under: NotesCrypto.makeMasterKey())
  let pushed = try push(
    makeNote(body: .locked(Data([2, 9, 9]))),
    gets: .conflict(current: row(version: 2, content: .live(unreadable))))
  #expect(pushed.edit == .rebase(base: 2))
  #expect(pushed.copy == nil)
}

@Test func aPlainEditMeetingAnotherDevicesLockTakesTheLockAndCopiesTheLocalText() throws {
  let lock = Data([2, 9, 9])
  let pushed = try push(
    makeNote(body: .text("# Trip\nlocal")),
    gets: .conflict(current: row(version: 2, content: .live(lock))))
  #expect(pushed.edit == .take(.locked(lock), base: 2, editedAt: 55))
  #expect(
    pushed.copy
      == ConflictCopy(
        id: "copy", text: "Conflicted copy of “Trip”, 1970-01-01 00:00\n\n# Trip\nlocal",
        editedAt: 55))
}

@Test func aTombstoneMeetingALockedServerRowTakesIt() throws {
  let lock = Data([2, 9, 9])
  let pushed = try push(
    makeNote(body: .deleted), gets: .conflict(current: row(version: 2, content: .live(lock))))
  #expect(pushed.edit == .take(.locked(lock), base: 2, editedAt: 55))
  #expect(pushed.copy == nil)
}

@Test func aTombstoneAgainstServerTextResurrectsTheServerRow() throws {
  let serverText = try sealed("server")
  #expect(
    try push(
      makeNote(body: .deleted),
      gets: .conflict(current: row(version: 2, content: .live(serverText)))
    ).edit
      == .take(.text("server"), base: 2, editedAt: 55))
}

@Test func theSameTextOnBothSidesIsTheDevicesOwnUpload() throws {
  let sameText = try sealed("local")
  #expect(
    try push(makeNote(), gets: .conflict(current: row(version: 2, content: .live(sameText)))).edit
      == .stand(base: 2))
}

@Test func differentTextsRebaseTheNoteAndAddItsConflictCopy() throws {
  let pushed = try push(
    makeNote(), gets: .conflict(current: row(version: 2, content: .live(try sealed("server")))))
  #expect(pushed.edit == .rebase(base: 2))
  #expect(
    pushed.copy
      == ConflictCopy(
        id: "copy", text: "Conflicted copy of “local”, 1970-01-01 00:00\n\nserver", editedAt: 55))
}

@Test func aCopysIDIsDrawnOnlyForACopy() throws {
  var drawn = 0
  let outcomes: [PutNoteOutcome] = [
    .applied(version: 3), .conflict(current: nil),
    .conflict(current: row(version: 2, content: .deleted)),
    .conflict(current: row(version: 2, content: .live(try sealed("local")))),
  ]
  for outcome in outcomes {
    _ = try SyncDecisions.pushWrite(
      local: makeNote(), outcome: outcome, key: key, timeZone: .gmt,
      newID: {
        drawn += 1
        return "copy"
      })
  }
  #expect(drawn == 0)
}

@Test func aServerBlobTheKeyCannotOpenEndsThePushAsUndecryptable() throws {
  let unreadable = try sealed("server", under: NotesCrypto.makeMasterKey())
  let anotherNotes = try sealed("server", id: "another-id")
  for blob in [unreadable, anotherNotes] {
    for local in [makeNote(), makeNote(body: .deleted)] {
      #expect(throws: SyncEnd.undecryptable(id: serverID, version: 2, editedAt: 55)) {
        try push(local, gets: .conflict(current: row(version: 2, content: .live(blob))))
      }
    }
  }
}

@Test func aTombstoneGoesUpAsADelete() throws {
  #expect(try SyncDecisions.wireContent(of: makeNote(body: .deleted), key: key) == .deleted)
}

@Test func aLockedNoteGoesUpAsItsStoredBlob() throws {
  let held = Data([2, 9, 9])
  #expect(try SyncDecisions.wireContent(of: makeNote(body: .locked(held)), key: key) == .live(held))
}

@Test func aPlainNoteGoesUpSealedForItsOwnID() throws {
  let sent = try SyncDecisions.wireContent(of: makeNote(), key: key)
  guard case .live(let blob) = sent else {
    Issue.record("a plain note's push sent \(sent), not a sealed blob")
    return
  }
  #expect(try NotesCrypto.decryptNote(blob, id: serverID, key: key) == "local")
}

private func clean(_ base: Int, blob: Data? = nil) -> [String: Note] {
  let note = makeNote(body: blob.map(Body.locked) ?? .text("local"), base: base, dirty: false)
  return [note.id: note]
}

/// A pull write as the store guards it: the note, the revision it was read with (nil: no note, so it inserts), the
/// edit, and the copy a pull never makes.
private struct Landing: Equatable {
  var id = serverID
  let revision: Int?
  let edit: Edit
  var copy: ConflictCopy?
}

private func pull(_ local: [String: Note], _ rows: NoteRow...) throws -> [Landing] {
  try SyncDecisions.pullWrites(local: local, rows: rows, key: key).map {
    Landing(id: $0.id, revision: $0.read?.revision, edit: $0.edit, copy: $0.copy)
  }
}

@Test func aDirtyNoteIsLeftAloneWhateverThePageHolds() throws {
  let serverText = try sealed("server")
  let local = [serverID: makeNote(base: 1)]
  #expect(try pull(local, row(version: 3, content: .live(serverText))) == [])
  #expect(try pull(local, row(version: 3, content: .deleted)) == [])
}

@Test func aRowTheKeyCannotOpenIsNeverOpenedForANoteThePageLeavesAlone() throws {
  let unreadable = try sealed("server", under: NotesCrypto.makeMasterKey())
  #expect(
    try pull([serverID: makeNote(base: 1)], row(version: 3, content: .live(unreadable))) == [],
    "a waiting note")
  #expect(
    try pull(clean(3), row(version: 3, content: .live(unreadable))) == [], "the device's own upload"
  )
}

@Test func aCleanNoteOnALivingRowsVersionIsTheDevicesOwnUploadComeBack() throws {
  #expect(try pull(clean(2), row(version: 2, content: .live(try sealed("server")))) == [])
}

@Test func aDeletedRowAtOrAfterTheNotesVersionRemovesTheCleanNote() throws {
  #expect(
    try pull(clean(2), row(version: 2, content: .deleted)) == [Landing(revision: 7, edit: .remove)])
  #expect(
    try pull(clean(2), row(version: 3, content: .deleted)) == [Landing(revision: 7, edit: .remove)])
}

@Test func aDeletedRowForANoteTheStoreLacksWritesNothing() throws {
  #expect(try pull([:], row(version: 3, content: .deleted)) == [])
}

@Test func anOlderServerRowRebasesACleanNoteOntoItsVersion() throws {
  let serverText = try sealed("server")
  #expect(
    try pull(clean(2), row(version: 1, content: .live(serverText))) == [
      Landing(revision: 7, edit: .rebase(base: 1))
    ])
  #expect(
    try pull(clean(2), row(version: 1, content: .deleted)) == [
      Landing(revision: 7, edit: .rebase(base: 1))
    ])
}

@Test func aNewerLivingRowReplacesTheCleanNoteWithTheServersTextAndEditTime() throws {
  let serverText = try sealed("server")
  #expect(
    try pull(clean(2), row(version: 3, content: .live(serverText)))
      == [Landing(revision: 7, edit: .take(.text("server"), base: 3, editedAt: 55))])
}

@Test func aLivingRowForANoteTheStoreLacksInsertsTheNote() throws {
  #expect(
    try pull([:], row(version: 3, content: .live(try sealed("server"))))
      == [Landing(revision: nil, edit: .take(.text("server"), base: 3, editedAt: 55))])
}

@Test func aLockedBlobIsPulledVerbatimWithoutTheKey() throws {
  let held = Data([2, 5])
  #expect(
    try pull([:], row(version: 3, content: .live(held)))
      == [Landing(revision: nil, edit: .take(.locked(held), base: 3, editedAt: 55))])
  #expect(
    try pull(clean(2, blob: Data([2, 4])), row(version: 3, content: .live(held)))
      == [Landing(revision: 7, edit: .take(.locked(held), base: 3, editedAt: 55))])
}

@Test func aServerBlobTheKeyCannotOpenEndsThePullAsUndecryptable() throws {
  let unreadable = try sealed("server", under: NotesCrypto.makeMasterKey())
  let anotherNotes = try sealed("server", id: "another-id")
  for blob in [unreadable, anotherNotes] {
    #expect(throws: SyncEnd.undecryptable(id: serverID, version: 3, editedAt: 55)) {
      try pull([:], row(version: 3, content: .live(blob)))
    }
  }
}

@Test func aPageHoldingTwoVersionsOfOneNoteInsertsThenReplaces() throws {
  let serverText = try sealed("server")
  #expect(
    try pull(
      [:], row(version: 3, content: .live(serverText)), row(version: 4, content: .live(serverText)))
      == [
        Landing(revision: nil, edit: .take(.text("server"), base: 3, editedAt: 55)),
        Landing(
          revision: Note.syncInsertRevision, edit: .take(.text("server"), base: 4, editedAt: 55)),
      ])
}

@Test func aPageHoldingTwoNewerVersionsOfACleanNoteReplacesItTwiceUnderItsRevision() throws {
  let serverText = try sealed("server")
  #expect(
    try pull(
      clean(2), row(version: 3, content: .live(serverText)),
      row(version: 4, content: .live(serverText)))
      == [
        Landing(revision: 7, edit: .take(.text("server"), base: 3, editedAt: 55)),
        Landing(revision: 7, edit: .take(.text("server"), base: 4, editedAt: 55)),
      ])
}

@Test func aPageHoldingADeleteThenALivingRowRemovesThenInserts() throws {
  let serverText = try sealed("server")
  #expect(
    try pull(
      clean(2), row(version: 3, content: .deleted), row(version: 4, content: .live(serverText)))
      == [
        Landing(revision: 7, edit: .remove),
        Landing(revision: nil, edit: .take(.text("server"), base: 4, editedAt: 55)),
      ])
}

@Test func aRebaseKeepsTheRowsAfterItInThePageFromWriting() throws {
  let serverText = try sealed("server")
  let rebase = [Landing(revision: 7, edit: .rebase(base: 1))]
  #expect(
    try pull(
      clean(2), row(version: 1, content: .live(serverText)),
      row(version: 4, content: .live(serverText))) == rebase)
  let locked = makeNote(body: .locked(Data([2, 7])), base: 2, dirty: false)
  #expect(
    try pull(
      [serverID: locked], row(version: 1, content: .live(serverText)),
      row(version: 4, content: .live(serverText)))
      == rebase)
}

private func page(epoch: String, ids: [String] = ["a"], next: Int = 9, more: Bool)
  -> ChangesResponse
{
  ChangesResponse(
    epoch: epoch,
    notes: ids.map { NoteRow(id: $0, version: 1, content: .live(Data()), updatedAt: 1) },
    next: next, hasMore: more)
}

private let fresh = PullPoint(resume: 0, epoch: nil, isResyncing: false)
private let afterFirstPage = PullPoint(resume: 1, epoch: "e1", isResyncing: true)
private let settled = PullPoint(resume: 5, epoch: "e1", isResyncing: false)

@Test func aNewEpochIsWalkedAgainFromZero() {
  #expect(
    SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e2", more: false))
      == .refetchFromZero)
  #expect(
    SyncDecisions.walkPlan(point: settled, since: 1, page: page(epoch: "e2", more: false))
      == .refetchFromZero)
  #expect(
    SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e2", next: 5, more: true))
      == .refetchFromZero)
}

@Test func onlyAPageThatAsksForTheSamePointAgainWhileSayingMoreIsStalled() {
  #expect(
    SyncDecisions.walkPlan(point: fresh, since: 0, page: page(epoch: "e1", next: 0, more: true))
      == .stalled)
  #expect(
    SyncDecisions.walkPlan(
      point: afterFirstPage, since: 1, page: page(epoch: "e1", next: 1, more: true)) == .stalled)
  #expect(
    SyncDecisions.walkPlan(
      point: afterFirstPage, since: 1, page: page(epoch: "e1", next: 0, more: true))
      == .apply(.continued(ids: ["a"])))
  #expect(
    SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e1", next: 5, more: false))
      == .apply(.none))
}

@Test func theFirstPageOfANewEpochStartsTheWalkOrEndsItWhenThePageIsTheLast() {
  #expect(
    SyncDecisions.walkPlan(point: fresh, since: 0, page: page(epoch: "e1", more: true))
      == .apply(.started(ids: ["a"])))
  #expect(
    SyncDecisions.walkPlan(point: settled, since: 0, page: page(epoch: "e2", more: false))
      == .apply(.startedAndEnded(ids: ["a"])))
}

@Test func anOrdinaryPageIsNoWalk() {
  #expect(
    SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e1", more: false))
      == .apply(.none))
  #expect(
    SyncDecisions.walkPlan(point: settled, since: 5, page: page(epoch: "e1", more: true))
      == .apply(.none))
}

@Test func aPendingWalkContinuesWithAMorePageAndEndsWithTheLastOne() {
  #expect(
    SyncDecisions.walkPlan(point: afterFirstPage, since: 1, page: page(epoch: "e1", more: true))
      == .apply(.continued(ids: ["a"])))
  #expect(
    SyncDecisions.walkPlan(point: afterFirstPage, since: 1, page: page(epoch: "e1", more: false))
      == .apply(.ended(ids: ["a"])))
}

private let english = Locale(identifier: "en_US")
private var utcCalendar: Calendar {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = .gmt
  return calendar
}

private let day = 86_400_000

@Test func aRelativeDateIsReadFromTheNowGiven() {
  #expect(Note.relativeDate(of: 0, now: day, locale: english, calendar: utcCalendar) == "yesterday")
  #expect(
    Note.relativeDate(of: 0, now: 3 * day, locale: english, calendar: utcCalendar) == "3 days ago")
  #expect(
    Note.relativeDate(of: 0, now: 3_600_000, locale: english, calendar: utcCalendar) == "1 hour ago"
  )
}

private func statusCases() -> [(end: SyncEnd?, refusals: Refusals, status: SyncStatus)] {
  let keychain =
    "Notes can't read its key in the Keychain. Unlock the device. Notes will try again."
  let keyring =
    "The server's password record is damaged. "
    + "Notes can't sync, lock, unlock or change a password until it is repaired."
  let server = "Notes couldn't sync. The server had a problem. It will try again."
  let couldNot = "Notes couldn't sync. It will try again."
  let tooLarge = SyncStatus.failed("“Big” is too large to sync. Shorten it or split it.")
  let rejected = SyncStatus.failed("“Bad” couldn't sync. Copy its text into a new note.")
  let big = Refusals(tooLarge: .titled("Big"), rejected: nil)
  let bad = Refusals(tooLarge: nil, rejected: .titled("Bad"))
  let both = Refusals(tooLarge: .titled("Big"), rejected: .titled("Bad"))
  let undecryptable = SyncStatus.failed(
    "A note last edited yesterday couldn't be decrypted. Notes stopped syncing.")
  return [
    (nil, Refusals(), .idle),
    (.offline, Refusals(), .idle),
    (nil, big, tooLarge),
    (nil, bad, rejected),
    (nil, both, tooLarge),
    (.offline, big, tooLarge),
    (.offline, bad, rejected),
    (.needsUnlock(.noKeyOnDevice), Refusals(), .needsUnlock),
    (.needsUnlock(.keyringOfAnotherKey), big, .needsUnlock),
    (.keychainUnreadable, Refusals(), .failed(keychain)),
    (.keychainUnreadable, big, .failed(keychain)),
    (.keyringUnusable, Refusals(), .failed(keyring)),
    (.keyringUnusable, big, .failed(keyring)),
    (.serverProblem, Refusals(), .retrying(server)),
    (.serverProblem, big, .retrying(server)),
    (.cantSync, Refusals(), .retrying(couldNot)),
    (.cantSync, big, .retrying(couldNot)),
    (.undecryptable(id: serverID, version: 3, editedAt: 55), Refusals(), undecryptable),
    (.undecryptable(id: serverID, version: 3, editedAt: 55), big, undecryptable),
  ]
}

@Test(arguments: statusCases())
func theStatusOfASyncIsChosenByItsEndAndItsRefusals(
  end: SyncEnd?, refusals: Refusals, status: SyncStatus
) {
  #expect(
    SyncStatus(end: end, refusals: refusals, now: 55 + day, locale: english, calendar: utcCalendar)
      == status)
}

@Test(arguments: [
  (NotesAPIError.network, SyncEnd.offline),
  (.serverError(500), .serverProblem),
  (.badResponse, .serverProblem),
  (.badRequest, .cantSync),
  (.tooLarge, .cantSync),
  (.cancelled, .cantSync),
])
func anAPIErrorEndsTheSyncByItsKind(error: NotesAPIError, end: SyncEnd) {
  #expect(SyncEnd(error) == end)
}

@Test(.temporaryFolder) func aSyncWhoseCallerIsCancelledRunsToItsEnd() async throws {
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let api = HeldKeyringAPI(fake)
  let store = try await openStore(at: tempStoreURL("unit"))
  let sync = Sync(
    store: store, api: api, locale: english, calendar: utcCalendar, now: { testNow },
    masterKey: { key })
  let id = testID()
  try await store.createNote(id: id, text: "typed before the window closed", now: 1)

  let caller = Task { await sync.syncNow() }
  await api.untilHeld()
  caller.cancel()
  await api.release()

  #expect(await caller.value == .idle, "the caller's cancellation ended the sync")
  #expect(await fake.row(id: id) != nil, "the note did not go up after its caller was cancelled")
}

@Test(.temporaryFolder) func aRebasedNoteIsPushedAgainOnceHoweverOftenTheServerMoves() async throws
{
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let store = try await openStore(at: tempStoreURL("unit"))
  let sync = Sync(
    store: store, api: EditsArrivingAPI(fake), locale: english, calendar: utcCalendar,
    now: { testNow }, masterKey: { key })
  let id = testID()
  try await store.createNote(id: id, text: "local", now: 1)
  #expect(await sync.syncNow() == .idle)
  try await editNote(store, id, to: "local v2", now: 2)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.base == 3, "the note stands on version \(note.base), not on the server's third")
  #expect(note.isDirty, "the rebase of the second push went up in the same sync")
  #expect(
    await fake.putCalls().filter { $0 == id }.count == 3,
    "the first upload and two pushes after a rebase")
}

@Test(.temporaryFolder) func aSyncDatesItsSentenceInTheCalendarItWasGiven() async throws {
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let id = testID()
  await fake.overwriteRow(
    id: id, version: 1, deleted: false,
    blob: try sealed("opaque", id: id, under: NotesCrypto.makeMasterKey()))
  // The fake's clock starts at 2023-11-14 22:13 UTC, 06:13 on the 15th at UTC+8: 40 hours on is two calendar days
  // later in UTC and one at UTC+8.
  let now = try #require(await fake.row(id: id)?.updatedAt) + 40 * 3_600_000
  var eastern = Calendar(identifier: .gregorian)
  eastern.timeZone = try #require(TimeZone(secondsFromGMT: 8 * 3600))

  func status(in calendar: Calendar) async throws -> SyncStatus {
    let sync = Sync(
      store: try await openStore(at: tempStoreURL("unit")), api: fake, locale: english,
      calendar: calendar,
      now: { now }, masterKey: { key })
    return await sync.syncNow()
  }
  #expect(
    try await status(in: utcCalendar)
      == .failed("A note last edited 2 days ago couldn't be decrypted. Notes stopped syncing."))
  #expect(
    try await status(in: eastern)
      == .failed("A note last edited yesterday couldn't be decrypted. Notes stopped syncing."))
}

@Test func theUndecryptableSentenceIsWordedInTheLocalesLanguage() {
  let sentence = "A note last edited 2 days ago couldn't be decrypted. Notes stopped syncing."
  #expect(
    SyncMessages.undecryptable(editedAt: 0, now: 2 * day, locale: english, calendar: utcCalendar)
      == sentence)
  #expect(
    SyncMessages.undecryptable(
      editedAt: 0, now: 2 * day, locale: Locale(identifier: "fr_FR"), calendar: utcCalendar)
      != sentence)
}

@Test func theUndecryptableSentencesDayIsTheCalendarGiven() throws {
  var far = Calendar(identifier: .gregorian)
  far.timeZone = try #require(TimeZone(secondsFromGMT: 14 * 3600))
  // 2023-11-14 22:13 UTC, and an edit 40 hours before it: the day before in UTC, two days before at UTC+14.
  let now = 1_700_000_000_000
  let editedAt = now - 40 * 3_600_000

  #expect(
    SyncMessages.undecryptable(editedAt: editedAt, now: now, locale: english, calendar: utcCalendar)
      == "A note last edited yesterday couldn't be decrypted. Notes stopped syncing.")
  #expect(
    SyncMessages.undecryptable(editedAt: editedAt, now: now, locale: english, calendar: far)
      == "A note last edited 2 days ago couldn't be decrypted. Notes stopped syncing.")
}

@Test func theUndecryptableSentenceDatesTheRowsEditTimeInMilliseconds() {
  let editedAt = 3_153_600_000
  #expect(
    SyncMessages.undecryptable(
      editedAt: editedAt, now: editedAt + day, locale: english, calendar: utcCalendar)
      == "A note last edited yesterday couldn't be decrypted. Notes stopped syncing.")
}

@Test func aRefusalKeepsTheFirstNoteOfItsKindAndLeavesTheOtherKindAlone() {
  let (big, bad, later) = (
    RefusedNote.titled("Big"), RefusedNote.titled("Bad"), RefusedNote.locked(editedAt: 9)
  )
  let both = Refusals(tooLarge: big, rejected: bad)

  #expect(Refusals().refusing(.tooLarge, note: big) == Refusals(tooLarge: big, rejected: nil))
  #expect(Refusals().refusing(.badRequest, note: bad) == Refusals(tooLarge: nil, rejected: bad))
  #expect(both.refusing(.tooLarge, note: later) == both)
  #expect(both.refusing(.badRequest, note: later) == both)
  #expect(Refusals(rejected: bad).refusing(.tooLarge, note: big) == both)
}

@Test(arguments: [NotesAPIError.network, .serverError(500), .badResponse, .cancelled])
func anErrorThatIsNoNotesOwnRefusalEndsTheSync(error: NotesAPIError) {
  #expect(
    Refusals(tooLarge: .titled("Big"), rejected: .titled("Bad")).refusing(
      error, note: .titled("Third")) == nil)
}

@Test func aRefusedNoteIsNamedByItsTitleAndALockedOneByItsEditTime() throws {
  let locked = makeNote(body: .locked(Data([0x02])))
  #expect(RefusedNote(makeNote(body: .text("# Trip **plan**"))) == .titled("Trip plan"))
  #expect(RefusedNote(locked) == .locked(editedAt: locked.updatedAt))
  let now = locked.updatedAt + 2 * day
  #expect(
    SyncMessages.tooLarge(
      .locked(editedAt: locked.updatedAt), now: now, locale: english, calendar: utcCalendar)
      == "A locked note last edited 2 days ago is too large to sync. Shorten it or split it.")
  #expect(
    SyncMessages.rejected(
      .locked(editedAt: locked.updatedAt), now: now, locale: english, calendar: utcCalendar)
      == "A locked note last edited 2 days ago couldn't sync. Copy its text into a new note.")
}

@Test func aKeyringOfAnotherKeyNeedsUnlockAndOneOfThisKeyPasses() throws {
  let other = try makeKeyringData(key: NotesCrypto.makeMasterKey())
  #expect(SyncDecisions.keyringCheck(blob: other, key: key) == .needsUnlock(.keyringOfAnotherKey))
  #expect(SyncDecisions.keyringCheck(blob: try makeKeyringData(key: key), key: key) == nil)
}

@Test func anUnreadableKeyringIsKeyringUnusableNotNeedsUnlock() throws {
  #expect(SyncDecisions.keyringCheck(blob: Data([1, 2, 3]), key: key) == .keyringUnusable)
  var otherFormat = try #require(
    JSONSerialization.jsonObject(with: try makeKeyringData(key: key)) as? [String: Any],
    "the keyring fixture is a JSON object")
  otherFormat["format"] = 2
  #expect(
    SyncDecisions.keyringCheck(
      blob: try JSONSerialization.data(withJSONObject: otherFormat), key: key) == .keyringUnusable)
}

@Test func theConflictCopysLineDatesTheServersEditToTheMinuteInTheZoneGiven() throws {
  let utc = try #require(TimeZone(identifier: "UTC"))
  let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
  #expect(
    SyncDecisions.conflictCopyText(
      localTitle: "Trip", editedAt: 1_700_000_000_000, copied: "server text", timeZone: utc)
      == "Conflicted copy of “Trip”, 2023-11-14 22:13\n\nserver text")
  #expect(
    SyncDecisions.conflictCopyText(
      localTitle: "Trip", editedAt: 1_700_000_000_000, copied: "server text", timeZone: tokyo)
      == "Conflicted copy of “Trip”, 2023-11-15 07:13\n\nserver text")
}

@Test func aNoteTitlesItselfFromItsFirstNonEmptyLine() {
  func title(_ text: String?) -> String {
    Note.title(of: text)
  }
  #expect(title("first\nsecond") == "first")
  #expect(title("\n \nsecond") == "second")
  #expect(title("first\r\nsecond") == "first")
  #expect(title("  spaced  \nsecond") == "spaced")
  #expect(title("") == "New Note")
  #expect(title("\n \n") == "New Note")
  #expect(title(nil) == "New Note")
}

@Test func aNotesTitleReadsItsFirstLineWithoutMarkdownMarkers() {
  func title(_ text: String) -> String {
    Note.title(of: text)
  }
  #expect(title("# Trip **plan**\nbody") == "Trip plan")
  #expect(title("see [maps](https://example.com)") == "see maps")
  #expect(title("[](https://example.com)\nbody") == "[](https://example.com)")
}

@Test func aLineStartingWithASpaceKeepsIt() {
  #expect(InlineMarkdown.plain(line: " indented") == " indented")
  #expect(InlineMarkdown.parse(line: " indented").headingLevel == 0)
}

@Test func plainReadsAHeadingWithoutItsMarkers() {
  #expect(InlineMarkdown.plain(line: "# One") == "One")
  #expect(InlineMarkdown.plain(line: "### **Bold** title") == "Bold title")
}

@Test func aHeadingsLevelIsItsCountOfMarkers() {
  #expect(InlineMarkdown.parse(line: "# One").headingLevel == 1)
  #expect(InlineMarkdown.parse(line: "### Three").headingLevel == 3)
}

@Test func plainDropsTheInlineMarkers() {
  #expect(InlineMarkdown.plain(line: "**bold** move") == "bold move")
  #expect(InlineMarkdown.plain(line: "*italic* move") == "italic move")
  #expect(InlineMarkdown.plain(line: "`code` move") == "code move")
}

@Test func plainKeepsALinksText() {
  #expect(
    InlineMarkdown.plain(line: "see [example.com](https://example.com) now")
      == "see example.com now")
}

@Test func aLineThatReadsBlankIsTheEmptyString() {
  #expect(InlineMarkdown.plain(line: "") == "")
  #expect(InlineMarkdown.plain(line: "# ") == "")
}

@Test func plainLeavesWhatTheParserDoesNotKnowAsWritten() {
  #expect(InlineMarkdown.plain(line: "- plain item") == "- plain item")
  #expect(InlineMarkdown.plain(line: "#### four") == "#### four")
  #expect(InlineMarkdown.plain(line: "#tag") == "#tag")
  #expect(InlineMarkdown.parse(line: "#tag").headingLevel == 0)
}

private func makeUnlockedClient() async throws -> (
  store: LocalStore, sync: Sync, fake: FakeNotesAPI
) {
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await NotesSyncTestSupport.makeClient(fake: fake, key: key)
  return (store, sync, fake)
}

@Test(.temporaryFolder) func conflictEditedEditedKeepsLocalTextAndAddsCopy() async throws {
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let store = try await openStore(at: tempStoreURL("unit"))
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
  let sync = Sync(
    store: store, api: fake, locale: english, calendar: calendar, now: { testNow },
    masterKey: { key })

  let id = testID()
  try await store.createNote(id: id, text: "original", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.overwriteRow(
    id: id, version: 2, deleted: false, blob: try sealed("server text", id: id))
  let currentUpdatedAt = try #require(await fake.row(id: id)?.updatedAt)
  try await editNote(store, id, to: "local text", now: 2)

  #expect(await sync.syncNow() == .idle)
  let original = try #require(try await store.note(id: id))
  #expect(original.text == "local text")
  #expect(original.base == 3)
  #expect(!original.isDirty)
  let copy = try #require(try await store.notes().first { $0.id != id })
  #expect(copy.id == copy.id.lowercased())
  #expect(copy.text == "Conflicted copy of “local text”, 2023-11-15 07:13\n\nserver text")
  #expect(copy.base == 1)
  #expect(!copy.isDirty)
  #expect(copy.updatedAt == currentUpdatedAt)

  #expect(
    try NotesCrypto.decryptNote(try #require(await fake.row(id: id)?.blob), id: id, key: key)
      == "local text")
  let copyID = copy.id
  #expect(
    try NotesCrypto.decryptNote(
      try #require(await fake.row(id: copyID)?.blob), id: copyID, key: key) == copy.text)
}

@Test(.temporaryFolder) func conflictEditedDeletedLocalTextWinsAndUndeletes() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  let id = testID()
  try await store.createNote(id: id, text: "original", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.overwriteRow(id: id, version: 2, deleted: true, blob: nil)
  try await editNote(store, id, to: "local text", now: 2)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "local text")
  #expect(note.base == 3)
  #expect(!note.isDirty)

  let row = try #require(await fake.row(id: id))
  #expect(!row.isDeleted)
  #expect(try NotesCrypto.decryptNote(try #require(row.blob), id: id, key: key) == "local text")
}

@Test(.temporaryFolder) func theResumePointSurvivesReopeningTheStore() async throws {
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  await fake.setMaxPageSize(1)
  let path = try tempStoreURL("resume-point")

  let firstStore = try await openStore(at: path)
  let firstSync = Sync(
    store: firstStore, api: fake, locale: english, calendar: utcCalendar, now: { testNow },
    masterKey: { key })
  for index in 0..<3 {
    let id = testID()
    await fake.overwriteRow(
      id: id, version: 1, deleted: false, blob: try sealed("note \(index)", id: id))
  }
  #expect(await firstSync.syncNow() == .idle)
  let resumeAfterFirst = try await firstStore.pullPoint().resume
  #expect(resumeAfterFirst == 3)

  let reopened = try await openStore(at: path)
  let lateID = testID()
  await fake.overwriteRow(
    id: lateID, version: 1, deleted: false, blob: try sealed("late", id: lateID))
  let lateSync = Sync(
    store: reopened, api: fake, locale: english, calendar: utcCalendar, now: { testNow },
    masterKey: { key })
  #expect(await lateSync.syncNow() == .idle)
  #expect(
    await fake.changeCalls() == [0, 1, 2, 3, Int(resumeAfterFirst), Int(resumeAfterFirst) + 1])
  #expect(
    try await reopened.notes().compactMap(\.text).sorted() == [
      "late", "note 0", "note 1", "note 2",
    ])
}

@Test(.temporaryFolder) func restoredServerReuploadsNewerAndLostNotes() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  let newerID = testID()
  let lostID = testID()
  try await store.createNote(id: newerID, text: "v2 text", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.overwriteRow(
    id: newerID, version: 2, deleted: false, blob: try sealed("v2 text", id: newerID))
  try await store.createNote(id: lostID, text: "lost note", now: 2)
  #expect(await sync.syncNow() == .idle)

  await fake.replaceEpoch(
    "epoch-2", rows: [(newerID, 1, false, try sealed("old text", id: newerID))])

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.note(id: newerID)?.text == "v2 text")
  #expect(
    try await store.notes().allSatisfy { !$0.isDirty },
    "the sync that found the restore left a note waiting")
  #expect(try await store.pullPoint().isResyncing == false)
  #expect(
    try NotesCrypto.decryptNote(
      try #require(await fake.row(id: newerID)?.blob), id: newerID, key: key) == "v2 text")
  #expect(
    try NotesCrypto.decryptNote(
      try #require(await fake.row(id: lostID)?.blob), id: lostID, key: key) == "lost note")
}

@Test(.temporaryFolder) func undecryptableBlobEndsSyncWithoutMovingTheResumePoint() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  let id = testID()
  await fake.overwriteRow(
    id: id, version: 1, deleted: false,
    blob: try sealed("opaque", id: id, under: NotesCrypto.makeMasterKey()))

  #expect(
    await sync.syncNow()
      == .failed("A note last edited 2 days ago couldn't be decrypted. Notes stopped syncing."))
  #expect(try await store.pullPoint() == PullPoint(resume: 0, epoch: nil, isResyncing: false))
  #expect(await fake.changeCalls() == [0])
}

@Test(.temporaryFolder) func aMultipageResyncClearsItsPendingFlagWhenItFinishes() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  await fake.setMaxPageSize(1)
  for index in 0..<2 {
    let id = testID()
    await fake.overwriteRow(
      id: id, version: 1, deleted: false, blob: try sealed("row \(index)", id: id))
  }

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.pullPoint() == PullPoint(resume: 2, epoch: "epoch-1", isResyncing: false))
}

@Test(.temporaryFolder) func anOrdinaryPageMovesTheResumePointAndLeavesNoWalkPending() async throws
{
  let (store, sync, fake) = try await makeUnlockedClient()
  let id = testID()
  await fake.overwriteRow(id: id, version: 1, deleted: false, blob: try sealed("pulled", id: id))

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.pullPoint() == PullPoint(resume: 1, epoch: "epoch-1", isResyncing: false))
}

@Test(.temporaryFolder) func aServerProblemFailsTheSyncAndKeepsTheNoteDirty() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  let id = testID()
  try await store.createNote(id: id, text: "kept", now: 1)
  await fake.setPutError(id: id, error: .serverError(500))

  #expect(
    await sync.syncNow()
      == .retrying("Notes couldn't sync. The server had a problem. It will try again."))
  let note = try #require(try await store.note(id: id))
  #expect(note.isDirty)
  #expect(note.base == 0)
}

@Test(.temporaryFolder) func aTooLargeRefusalWinsOverARejectedOneAndNamesItsNote() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  let large = testID()
  let malformed = testID()
  try await store.createNote(id: large, text: "large", now: 1)
  try await store.createNote(id: malformed, text: "malformed", now: 2)
  await fake.setPutError(id: large, error: .tooLarge)
  await fake.setPutError(id: malformed, error: .badRequest)

  #expect(await sync.syncNow() == .failed("“large” is too large to sync. Shorten it or split it."))
}

@Test(.temporaryFolder) func thePushUploadsOldestEditFirst() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  // The ids sort against the edit order, so an order by id alone uploads the newer note first.
  let older = "b"
  let newer = "a"
  try await store.createNote(id: older, text: "older", now: 1)
  try await store.createNote(id: newer, text: "newer", now: 2)

  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == [older, newer])
}

@Test(.temporaryFolder) func notesWithOneEditTimeArePushedByTheirID() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  try await store.createNote(id: "b", text: "second", now: 1)
  try await store.createNote(id: "a", text: "first", now: 1)

  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == ["a", "b"])
}

@Test(.temporaryFolder) func aKeyringSealedForAnotherKeyEndsTheSyncAsNeedingUnlock() async throws {
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: NotesCrypto.makeMasterKey()))
  let (store, sync) = try await NotesSyncTestSupport.makeClient(fake: fake, key: key)
  try await store.createNote(id: testID(), text: "kept", now: 1)

  #expect(await sync.syncNow() == .needsUnlock)
  #expect(await fake.putCalls() == [])
  #expect(await fake.changeCalls() == [])
}

@Test(.temporaryFolder) func noKeyringOnTheServerEndsTheSyncAsNeedingUnlock() async throws {
  let fake = FakeNotesAPI()
  let (store, sync) = try await NotesSyncTestSupport.makeClient(fake: fake, key: key)
  try await store.createNote(id: testID(), text: "kept", now: 1)

  #expect(await sync.syncNow() == .needsUnlock)
  #expect(await fake.putCalls() == [])
}

@Test(.temporaryFolder) func noKeyInTheKeychainEndsTheSyncAsNeedingUnlock() async throws {
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let store = try await openStore(at: tempStoreURL("unit"))
  let sync = Sync(
    store: store, api: fake, locale: english, calendar: utcCalendar, now: { testNow },
    masterKey: { nil })

  #expect(await sync.syncNow() == .needsUnlock)
  #expect(await fake.changeCalls() == [])
}

private struct DiskFailure: Error {}

private actor FailingAPI: NotesAPI {
  func changes(since: Int) async throws -> ChangesResponse { throw DiskFailure() }
  func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome {
    throw DiskFailure()
  }
  func keyring() async throws -> KeyringState { throw DiskFailure() }
  func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
    throw DiskFailure()
  }
}

/// The first keyring read waits for release(), then answers as a request whose task is cancelled would.
private actor HeldKeyringAPI: NotesAPI {
  let fake: FakeNotesAPI
  private var held: CheckedContinuation<Void, Never>?
  private var heldSeen: CheckedContinuation<Void, Never>?
  private var reads = 0

  init(_ fake: FakeNotesAPI) {
    self.fake = fake
  }

  func untilHeld() async {
    if held != nil { return }
    await withCheckedContinuation { heldSeen = $0 }
  }

  func release() {
    held?.resume()
  }

  func keyring() async throws -> KeyringState {
    reads += 1
    if reads == 1 {
      await withCheckedContinuation {
        held = $0
        heldSeen?.resume()
      }
      if Task.isCancelled { throw NotesAPIError.cancelled }
    }
    return try await fake.keyring()
  }

  func changes(since: Int) async throws -> ChangesResponse { try await fake.changes(since: since) }
  func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome {
    try await fake.putNote(id: id, baseVersion: baseVersion, content: content)
  }
  func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
    try await fake.putKeyring(baseVersion: baseVersion, blob: blob)
  }
}

/// Another device's edit lands right before each upload of a note the server already holds.
private actor EditsArrivingAPI: NotesAPI {
  let fake: FakeNotesAPI
  private var arrived = 0

  init(_ fake: FakeNotesAPI) {
    self.fake = fake
  }

  func changes(since: Int) async throws -> ChangesResponse { try await fake.changes(since: since) }
  func keyring() async throws -> KeyringState { try await fake.keyring() }
  func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
    try await fake.putKeyring(baseVersion: baseVersion, blob: blob)
  }

  func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome {
    if let row = await fake.row(id: id) {
      arrived += 1
      let text = arrived % 2 == 0 ? "server one" : "server two"
      await fake.overwriteRow(
        id: id, version: row.version + 1, deleted: false,
        blob: try NotesCrypto.encryptNote(text, id: id, key: key))
    }
    return try await fake.putNote(id: id, baseVersion: baseVersion, content: content)
  }
}

@Test(.temporaryFolder) func aLocalFailureEndsTheSyncRetrying() async throws {
  let store = try await openStore(at: tempStoreURL("unit"))
  let sync = Sync(
    store: store, api: FailingAPI(), locale: english, calendar: utcCalendar, now: { testNow },
    masterKey: { key })

  #expect(await sync.syncNow() == .retrying("Notes couldn't sync. It will try again."))
}

@Test(.temporaryFolder) func aNewNoteStartsNeverUploadedAndDirtyAtTheCallersEditTime() async throws
{
  let store = try await openStore(at: tempStoreURL("create"))
  let id = testID()
  try await store.createNote(id: id, text: "first", now: 5)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "first")
  #expect(note.base == 0)
  #expect(note.isDirty)
  #expect(note.updatedAt == 5)
  #expect(note.revision != Note.syncInsertRevision)
}

@Test(.temporaryFolder) func aTextWriteMovesTheEditTime() async throws {
  let store = try await openStore(at: tempStoreURL("edit-time"))
  let id = testID()
  try await store.createNote(id: id, text: "first", now: 5)
  try await editNote(store, id, to: "second", now: 6)
  #expect(try await store.note(id: id)?.updatedAt == 6)
}

/// A clean row on version 3, edited at 100, that a pull left with "pulled" while an editor showed another text.
private func storeWithAPulledRow(at path: URL) async throws -> (store: LocalStore, note: Note) {
  let store = try await openStore(at: path)
  let id = testID()
  let pulled = NoteWrite(
    id: id, read: nil, edit: .take(.text("pulled"), base: 3, editedAt: 1_700_000_000_000),
    copy: nil)
  try await page(store, pulled)
  return (store, try #require(try await store.note(id: id)))
}

@Test(.temporaryFolder) func anEditTypedOverAnotherTextThanTheRowsKeepsBothAndBothWait()
  async throws
{
  let (store, pulled) = try await storeWithAPulledRow(at: tempStoreURL("typed-over-another"))
  let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))

  let answer = try await store.writeEdit(
    id: pulled.id, text: "# shown, typed", typedOver: "shown", ifRowIsLost: .dropsTheEdit, now: 9,
    timeZone: tokyo)

  let note = try #require(try await store.note(id: pulled.id))
  #expect(note.text == "# shown, typed")
  #expect(note.base == 3, "the note left the version its row stood on")
  #expect(note.isDirty)
  #expect(note.updatedAt == 9)
  let others = try await store.notes().filter { $0.id != pulled.id }
  let copy = try #require(others.first)
  #expect(others.count == 1)
  #expect(answer == .written(replacedTextIn: copy.id))
  #expect(copy.text == "Conflicted copy of “shown, typed”, 2023-11-15 07:13\n\npulled")
  #expect(
    copy.updatedAt == pulled.updatedAt, "the copy is dated by another time than the row's edit")
  #expect(copy.base == 0)
  #expect(copy.isDirty)
  #expect(
    Set([copy.revision, note.revision, Note.syncInsertRevision]).count == 3,
    "an app write took a revision that is not its own: a sync's answer could land over it")
}

@Test(.temporaryFolder) func aCopyTheStoreRefusesLeavesTheRowAsItWas() async throws {
  let path = try tempStoreURL("copy-refused")
  let (store, pulled) = try await storeWithAPulledRow(at: path)
  try await withFile(path, file: .mustExist) { db in
    try await db.write { tx in
      try tx.execute(
        "CREATE TRIGGER refuse BEFORE INSERT ON notes BEGIN SELECT RAISE(ABORT, 'refused'); END")
    }
  }

  await #expect(throws: (any Error).self) {
    try await store.writeEdit(
      id: pulled.id, text: "typed", typedOver: "shown", ifRowIsLost: .dropsTheEdit, now: 9,
      timeZone: .gmt)
  }
  #expect(
    try await store.notes() == [pulled], "the edit landed without the copy of what it replaced")
}

/// The text tells whether a row moved: its version and its revision do not.
@Test(.temporaryFolder) func anEditTypedOverTheTextTheRowHoldsMakesNoCopyWhateverVersionItMovedTo()
  async throws
{
  let (store, pulled) = try await storeWithAPulledRow(at: tempStoreURL("typed-over-its-own"))
  try #require(
    try await store.writeEdit(
      id: pulled.id, text: "typed", typedOver: "pulled", ifRowIsLost: .dropsTheEdit, now: 9,
      timeZone: .gmt) == .written(replacedTextIn: nil))
  let sent = try #require(try await store.note(id: pulled.id))
  try #require(try await answer(store, sent, .stand(base: 4)))

  #expect(
    try await store.writeEdit(
      id: pulled.id, text: "typed on", typedOver: "typed", ifRowIsLost: .dropsTheEdit, now: 10,
      timeZone: .gmt) == .written(replacedTextIn: nil))
  #expect(try await store.notes().map(\.text) == ["typed on"])
  #expect(try await store.note(id: pulled.id)?.base == 4)
}

@Test(.temporaryFolder) func anEditThatLeavesTheTextTheRowHoldsAlreadyMakesNoCopy() async throws {
  let (store, pulled) = try await storeWithAPulledRow(at: tempStoreURL("typed-the-same"))
  #expect(
    try await store.writeEdit(
      id: pulled.id, text: "pulled", typedOver: "pulle", ifRowIsLost: .dropsTheEdit, now: 9,
      timeZone: .gmt) == .written(replacedTextIn: nil))
  #expect(try await store.notes().map(\.text) == ["pulled"])
}

/// What is typed on goes into the one copy while nobody wrote that, and into another once somebody did.
@Test(.temporaryFolder) func whatIsTypedIntoALockedNoteGoesIntoOneCopyDatedByTheLockAndWaits()
  async throws
{
  let store = try await openStore(at: tempStoreURL("typed-into-locked"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let blob = try makeLockedNoteData("secret", id: id, password: lockPassword).blob
  try await lockNote(store, id, blob: blob, now: 1_700_000_000_000)
  let locked = try #require(try await store.note(id: id))
  func typed(_ text: String, after copy: TypedCopy?) async throws -> TypedCopy {
    let answer = try await store.writeEdit(
      id: id, text: text, typedOver: "secret",
      ifRowIsLost: .keepsTheEdit(in: copy, bringsBack: true),
      now: 9, timeZone: .gmt)
    return try #require(answer.copy, "the edit over the lock ended \(answer)")
  }

  let first = try await typed("# typed", after: nil)
  let row = try #require(try await store.note(id: first.id))
  #expect(row.text == "Conflicted copy of “typed”, 2023-11-14 22:13\n\n# typed")
  #expect(row.updatedAt == locked.updatedAt)
  #expect(row.base == 0)
  #expect(row.isDirty)
  try #require(try await answer(store, row, .stand(base: 1)))

  let second = try await typed("typed on", after: first)
  #expect(second.id == first.id)
  let rewritten = try #require(try await store.note(id: first.id))
  #expect(rewritten.text == "Conflicted copy of “typed on”, 2023-11-14 22:13\n\ntyped on")
  #expect(rewritten.base == 1)
  #expect(rewritten.isDirty)
  #expect(
    Set([rewritten.revision, row.revision, locked.revision, Note.syncInsertRevision]).count == 4,
    "an app write took a revision that is not its own: a sync's answer could land over it")

  try await editNote(store, first.id, to: "the user's own", now: 10)
  let third = try await typed("typed further", after: second)
  #expect(third.id != first.id, "the edit was written over what the user made of the copy")
  #expect(try await store.note(id: first.id)?.text == "the user's own")
  #expect(try await store.note(id: id) == locked, "the edits touched the locked row")
}

@Test(.temporaryFolder) func anEditOfATombstoneWritesNothingAndSaysSo() async throws {
  let store = try await openStore(at: tempStoreURL("text-on-tombstone"))
  let id = testID()
  try await store.createNote(id: id, text: "kept", now: 1)
  #expect(try await answer(store, try #require(try await store.note(id: id)), .stand(base: 1)))
  _ = try #require(try await store.deleteNote(id: id, now: 2))
  let tombstone = try #require(try await store.note(id: id))

  #expect(
    try await store.writeEdit(
      id: id, text: "typed after the delete", typedOver: "kept",
      ifRowIsLost: .keepsTheEdit(in: nil, bringsBack: false), now: 3, timeZone: .gmt)
      == .notWritten(.deleted))
  #expect(try await store.note(id: id) == tombstone)
}

@Test(.temporaryFolder) func sealingAPlainNoteSealsTheTextTheRowHolds() async throws {
  let store = try await openStore(at: tempStoreURL("seal"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let plain = try #require(try await store.note(id: id))
  let sealed = Mutex("")
  let landed = try await store.sealPlainNote(id: id, now: 2) { text in
    sealed.withLock { $0 = text }
    return try makeLockedNoteData(text, id: id, password: lockPassword).blob
  }
  #expect(sealed.withLock { $0 } == "secret")
  let note = try #require(try await store.note(id: id))
  #expect(landed == .sealed(note), "the seal answered another row than the one it left")
  #expect(note.text == nil)
  #expect(note.isLocked)
  #expect(note.isDirty)
  #expect(note.updatedAt == 2)
  #expect(note.revision > plain.revision)
}

@Test(.temporaryFolder) func sealingAnAlreadyLockedNoteWritesNothing() async throws {
  let store = try await openStore(at: tempStoreURL("double-lock"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 100)
  let blob = try makeLockedNoteData("secret", id: id, password: lockPassword).blob
  try await lockNote(store, id, blob: blob, now: 200)

  let locked = try #require(try await store.note(id: id))
  #expect(
    try await store.sealPlainNote(id: id, now: 300) { _ in Data([2, 9, 9]) }
      == .notPlain(locked: locked), "a press does not learn that the note is locked")
  #expect(try await store.note(id: id) == locked)
  #expect(locked.blob == blob)
}

@Test(.temporaryFolder)
func aLockedBlobWriteLandsOnlyAgainstTheBlobTheRowHoldsAndNamesOnlyWhatItWrote() async throws {
  let store = try await openStore(at: tempStoreURL("blob-cas"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let held = try makeLockedNoteData("secret", id: id, password: lockPassword).blob
  try await lockNote(store, id, blob: held, now: 2)
  let next = try makeLockedNoteData("rewrapped", id: id, password: lockPassword).blob
  let stale = try makeLockedNoteData("typed before", id: id, password: lockPassword).blob

  #expect(
    try await store.replaceLockedBlobs([BlobChange(id: id, expected: stale, blob: next)], now: 3)
      == [])
  let locked = try #require(try await store.note(id: id))
  #expect(locked.blob == held)
  #expect(
    try await store.replaceLockedBlobs([BlobChange(id: id, expected: held, blob: next)], now: 3)
      .map(\.id)
      == [id])
  let note = try #require(try await store.note(id: id))
  #expect(note.blob == next)
  #expect(note.isDirty)
  #expect(note.updatedAt == 3)
  #expect(note.revision > locked.revision)
}

@Test(.temporaryFolder)
func aRewrapAnswersTheLockedNotesItLeftAsTheyWereAndNoPlainOne() async throws {
  let store = try await openStore(at: tempStoreURL("blob-others"))
  let (moved, kept, plain) = (testID(), testID(), testID())
  for id in [moved, kept, plain] {
    try await store.createNote(id: id, text: "secret", now: 1)
  }
  let held = try makeLockedNoteData("secret", id: moved, password: lockPassword).blob
  try await lockNote(store, moved, blob: held, now: 2)
  let other = try makeLockedNoteData("secret", id: kept, password: "earlier").blob
  try await lockNote(store, kept, blob: other, now: 2)
  let next = try makeLockedNoteData("secret", id: moved, password: "another").blob

  let answer = try await store.rewrapLockedBlobsAnsweringTheOthers([
    BlobChange(id: moved, expected: held, blob: next)
  ])
  #expect(answer.rewrapped.map(\.blob) == [next])
  #expect(answer.others.map(\.blob) == [other])
  let stale = try await store.rewrapLockedBlobsAnsweringTheOthers([
    BlobChange(id: moved, expected: held, blob: next)
  ])
  #expect(stale.rewrapped == [])
  #expect(Set(stale.others.map(\.id)) == [moved, kept])
}

@Test(.temporaryFolder) func aRewrapLandsOnlyAgainstTheBlobTheRowHoldsAndKeepsTheRowsEditDate()
  async throws
{
  let store = try await openStore(at: tempStoreURL("blob-rewrap"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let held = try makeLockedNoteData("secret", id: id, password: lockPassword).blob
  try await lockNote(store, id, blob: held, now: 2)
  let next = try makeLockedNoteData("secret", id: id, password: "another").blob

  #expect(try await store.rewrapLockedBlobs([BlobChange(id: id, expected: next, blob: next)]) == [])
  let moved = try await store.rewrapLockedBlobs([BlobChange(id: id, expected: held, blob: next)])
  let note = try #require(try await store.note(id: id))
  #expect(moved == [note], "the rewrap answered another row than the one it left")
  #expect(note.blob == next)
  #expect(note.isDirty)
  #expect(note.updatedAt == 2)
}

@Test(.temporaryFolder) func deletingANoteNeverUploadedRemovesTheRow() async throws {
  let store = try await openStore(at: tempStoreURL("delete-fresh"))
  let id = testID()
  try await store.createNote(id: id, text: "gone", now: 1)
  _ = try #require(try await store.deleteNote(id: id, now: 2))
  #expect(try await store.note(id: id) == nil)
}

@Test(.temporaryFolder) func deletingAnUploadedNoteLeavesADirtyTombstoneDatedByTheDelete()
  async throws
{
  let store = try await openStore(at: tempStoreURL("delete-uploaded"))
  let id = testID()
  try await store.createNote(id: id, text: "kept", now: 1)
  let uploaded = try #require(try await store.note(id: id))
  #expect(try await answer(store, uploaded, .stand(base: 1)))
  _ = try #require(try await store.deleteNote(id: id, now: 2))
  let tombstone = try #require(try await store.note(id: id))
  #expect(tombstone.isDeleted)
  #expect(tombstone.text == nil)
  #expect(tombstone.blob == nil)
  #expect(tombstone.isDirty)
  #expect(tombstone.base == 1)
  #expect(tombstone.updatedAt == 2)
  #expect(tombstone.revision > uploaded.revision)
}

@Test(.temporaryFolder) func anEmptyNoteIsDiscardedByEitherDeleteShape() async throws {
  let store = try await openStore(at: tempStoreURL("discard"))
  let neverUploaded = testID()
  try await store.createNote(id: neverUploaded, text: "", now: 1)
  #expect(try await store.discardEmptyNote(id: neverUploaded, now: 2))
  #expect(try await store.note(id: neverUploaded) == nil)

  let uploaded = testID()
  try await store.createNote(id: uploaded, text: "", now: 1)
  let empty = try #require(try await store.note(id: uploaded))
  #expect(try await answer(store, empty, .stand(base: 1)))
  #expect(try await store.discardEmptyNote(id: uploaded, now: 3))
  let tombstone = try #require(try await store.note(id: uploaded))
  #expect(tombstone.isDeleted)
  #expect(tombstone.isDirty)
  #expect(tombstone.revision > empty.revision)
  #expect(tombstone.updatedAt == 3)
  #expect(try await store.notes().isEmpty)
}

@Test(.temporaryFolder) func discardingANoteWithTextALockOrATombstoneSaysFalseAndWritesNothing()
  async throws
{
  let store = try await openStore(at: tempStoreURL("discard-stays"))
  let withText = testID()
  let locked = testID()
  let tombstone = testID()
  for id in [withText, locked, tombstone] {
    try await store.createNote(id: id, text: "kept", now: 1)
  }
  let blob = try makeLockedNoteData("kept", id: locked, password: lockPassword).blob
  try await lockNote(store, locked, blob: blob, now: 2)
  #expect(
    try await answer(store, try #require(try await store.note(id: tombstone)), .stand(base: 1)))
  _ = try #require(try await store.deleteNote(id: tombstone, now: 3))
  let before = [
    try await store.note(id: withText), try await store.note(id: locked),
    try await store.note(id: tombstone),
  ]

  for id in [withText, locked, tombstone] {
    #expect(try await store.discardEmptyNote(id: id, now: 4) == false, "discarding \(id)")
  }
  #expect(
    [
      try await store.note(id: withText), try await store.note(id: locked),
      try await store.note(id: tombstone),
    ] == before)
}

@Test(.temporaryFolder) func aConflictCopyUnderAnIDWithCapitalsIsRefusedAndNothingLands()
  async throws
{
  let store = try await openStore(at: tempStoreURL("copy-id-capitals"))
  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  let note = try #require(try await store.note(id: id))
  let copyID = "0B79EC50-1111-4FBD-8654-4566A6B1A111"

  await #expect(throws: NoteIDNotLowercase(id: copyID)) {
    _ = try await answer(
      store, note, .rebase(base: 2), copy: ConflictCopy(id: copyID, text: "theirs", editedAt: 2))
  }
  #expect(try await store.note(id: copyID) == nil)
  #expect(try await store.note(id: id) == note)
}

private func answer(_ store: LocalStore, _ note: Note, _ edit: Edit, copy: ConflictCopy? = nil)
  async throws -> Bool
{
  try await store.writePushAnswer(NoteWrite(id: note.id, read: note, edit: edit, copy: copy))
}

private func capturedNote(_ store: LocalStore, text: String) async throws -> (
  id: String, captured: Note
) {
  let id = testID()
  try await store.createNote(id: id, text: text, now: 100)
  try await #require(try answer(store, try #require(try await store.note(id: id)), .stand(base: 1)))
  return (id, try #require(try await store.note(id: id)))
}

@Test(.temporaryFolder)
func restoringACapturedNoteWritesItsTextBackDirtyOnItsCapturedVersionAndTime() async throws {
  let store = try await openStore(at: tempStoreURL("restore-tombstone"))
  let (id, captured) = try await capturedNote(store, text: "kept")
  _ = try #require(try await store.deleteNote(id: id, now: 200))
  try await store.restore(captured)
  let restored = try #require(try await store.note(id: id))
  #expect(!restored.isDeleted)
  #expect(restored.text == "kept")
  #expect(restored.isDirty)
  #expect(restored.base == 1)
  #expect(restored.updatedAt == 100)
}

@Test(.temporaryFolder) func restoringACapturedNoteWhoseRowThePushRemovedRecreatesItDirty()
  async throws
{
  let store = try await openStore(at: tempStoreURL("restore-removed"))
  let (id, captured) = try await capturedNote(store, text: "gone")
  _ = try #require(try await store.deleteNote(id: id, now: 200))
  #expect(try await answer(store, try #require(try await store.note(id: id)), .remove))
  #expect(try await store.note(id: id) == nil)

  try await store.restore(captured)
  let recreated = try #require(try await store.note(id: id))
  #expect(recreated.text == "gone")
  #expect(recreated.isDirty)
  #expect(recreated.base == 1)
  #expect(recreated.updatedAt == 100)
}

@Test(.temporaryFolder) func restoringATombstoneCaptureIsRefusedBeforeAnyWrite() async throws {
  let store = try await openStore(at: tempStoreURL("restore-tombstone-capture"))
  let (id, _) = try await capturedNote(store, text: "kept")
  _ = try #require(try await store.deleteNote(id: id, now: 200))
  let tombstone = try #require(try await store.note(id: id))

  let refusal = try await #require(throws: LocalStoreError.self) {
    try await store.restore(tombstone)
  }
  #expect("\(refusal)".contains("restore of a deleted note \(id)"), "the restore threw \(refusal)")
  let after = try #require(try await store.note(id: id))
  #expect(after.isDeleted)
  #expect(after.revision == tombstone.revision)
}

@Test(.temporaryFolder) func aGuardedWriteWithAStaleRevisionWritesNothing() async throws {
  let store = try await openStore(at: tempStoreURL("cas"))
  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  let read = try #require(try await store.note(id: id))
  try await editNote(store, id, to: "v2", now: 2)

  #expect(try await answer(store, read, .stand(base: 3)) == false)
  #expect(try await answer(store, read, .rebase(base: 4)) == false)
  #expect(try await answer(store, read, .take(.text("server"), base: 4, editedAt: 9)) == false)
  #expect(try await answer(store, read, .remove) == false)
  #expect(
    try await answer(
      store, read, .rebase(base: 4), copy: ConflictCopy(id: "copy", text: "server", editedAt: 9))
      == false)
  let after = try #require(try await store.note(id: id))
  #expect(after.text == "v2")
  #expect(after.base == 3)
  #expect(after.isDirty)
  #expect(try await store.note(id: "copy") == nil)

  #expect(try await answer(store, after, .stand(base: 4)))
  let caught = try #require(try await store.note(id: id))
  #expect(caught.base == 4)
  #expect(!caught.isDirty)
}

private func uploadedNote(_ store: LocalStore, _ text: String, now: Int = 1) async throws -> String
{
  let id = testID()
  try await store.createNote(id: id, text: text, now: now)
  try await #require(try answer(store, try #require(try await store.note(id: id)), .stand(base: 1)))
  return id
}

@Test(.temporaryFolder) func aResurrectedNoteStandsOnTheServersVersionCleanAndLiving() async throws
{
  let store = try await openStore(at: tempStoreURL("resurrect"))
  let id = try await uploadedNote(store, "kept")
  _ = try #require(try await store.deleteNote(id: id, now: 2))
  let tombstone = try #require(try await store.note(id: id))

  #expect(try await answer(store, tombstone, .take(.text("server"), base: 4, editedAt: 9)))
  let note = try #require(try await store.note(id: id))
  #expect(!note.isDeleted)
  #expect(note.text == "server")
  #expect(note.base == 4)
  #expect(!note.isDirty)
  #expect(note.updatedAt == 9)
  #expect(note.revision == tombstone.revision)
}

@Test(.temporaryFolder)
func aNeverUploadedNoteDeletedDuringItsFirstUploadLeavesADirtyTombstoneOnTheAppliedVersion()
  async throws
{
  let store = try await openStore(at: tempStoreURL("first-upload-tombstone"))
  let id = testID()
  try await store.createNote(id: id, text: "gone", now: 1)
  let sent = try #require(try await store.note(id: id))
  _ = try #require(try await store.deleteNote(id: id, now: 2))
  #expect(try await store.note(id: id) == nil)

  #expect(try await answer(store, sent, .stand(base: 1)) == false)
  let tombstone = try #require(
    try await store.note(id: id), "the delete must reach the server, which now holds the note")
  #expect(tombstone.isDeleted)
  #expect(tombstone.isDirty)
  #expect(tombstone.base == 1)
  #expect(tombstone.updatedAt == sent.updatedAt)
}

@Test(.temporaryFolder)
func anAcceptedAnswerStandsARowEditedThenDeletedDuringTheUploadOnTheAppliedVersionStillDirty()
  async throws
{
  let store = try await openStore(at: tempStoreURL("cas-tombstone"))
  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  #expect(try await answer(store, try #require(try await store.note(id: id)), .stand(base: 1)))
  try await editNote(store, id, to: "v2", now: 2)
  let read = try #require(try await store.note(id: id))
  _ = try #require(try await store.deleteNote(id: id, now: 3))

  #expect(try await answer(store, read, .stand(base: 2)) == false)
  let tombstone = try #require(try await store.note(id: id))
  #expect(tombstone.isDeleted)
  #expect(tombstone.base == 2)
  #expect(tombstone.isDirty)

  try await store.restore(read)
  #expect(try await answer(store, read, .stand(base: 3)) == false)
  let restored = try #require(try await store.note(id: id))
  #expect(restored.text == "v2")
  #expect(restored.base == 3)
  #expect(restored.isDirty)

  #expect(try await answer(store, read, .stand(base: 9)) == false)
  #expect(try await store.note(id: id)?.base == 3)
}

private func page(_ store: LocalStore, _ writes: NoteWrite..., resume: Int = 1) async throws {
  try await store.writePullPage(writes: writes, resume: resume, epoch: "epoch", resync: .none)
}

@Test(.temporaryFolder) func syncWritesKeepTheRevisionAndEveryAppWriteMovesIt() async throws {
  let store = try await openStore(at: tempStoreURL("revisions"))
  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  let created = try #require(try await store.note(id: id))
  try await editNote(store, id, to: "v2", now: 2)
  let edited = try #require(try await store.note(id: id))
  #expect(edited.revision != created.revision, "a text write")

  try await page(
    store,
    NoteWrite(id: id, read: edited, edit: .take(.text("server"), base: 5, editedAt: 3), copy: nil))
  let pulled = try #require(try await store.note(id: id))
  #expect(pulled.revision == edited.revision, "a pulled row")
  #expect(try await answer(store, pulled, .stand(base: 5)))
  #expect(try await store.note(id: id)?.revision == edited.revision, "an accepted upload")
  try await page(
    store, NoteWrite(id: id, read: pulled, edit: .rebase(base: 6), copy: nil), resume: 2)
  #expect(try await store.note(id: id)?.revision == edited.revision, "a rebase")

  var taken = [("a create", created.revision), ("a text write", edited.revision)]
  let blob = try makeLockedNoteData("sealed", id: id, password: lockPassword).blob
  try await lockNote(store, id, blob: blob, now: 4)
  let locked = try #require(try await store.note(id: id))
  taken.append(("a seal", locked.revision))
  let next = try makeLockedNoteData("resealed", id: id, password: lockPassword).blob
  try await setLockedBlob(store, id, from: blob, blob: next, now: 5)
  taken.append(("a new blob", try #require(try await store.note(id: id)).revision))
  _ = try #require(try await store.deleteNote(id: id, now: 6))
  taken.append(("a delete", try #require(try await store.note(id: id)).revision))
  try await store.restore(locked)
  taken.append(("a restore", try #require(try await store.note(id: id)).revision))
  #expect(
    Set(taken.map(\.1)).count == taken.count, "each app write took a revision of its own: \(taken)")
}

@Test(.temporaryFolder) func aRevisionIsNeverTakenAgainAfterItsRowIsRemoved() async throws {
  let path = try tempStoreURL("revision-counter")
  let store = try await openStore(at: path)
  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)
  try await editNote(store, id, to: "typed again", now: 2)
  let edited = try #require(try await store.note(id: id))
  _ = try #require(try await store.deleteNote(id: id, now: 3))
  #expect(try await store.note(id: id) == nil)

  try await store.restore(edited)
  let restored = try #require(try await store.note(id: id))
  #expect(restored.revision > edited.revision)
  _ = try #require(try await store.deleteNote(id: id, now: 4))
  let other = testID()
  try await openStore(at: path).createNote(id: other, text: "after a relaunch", now: 5)
  #expect(try #require(try await store.note(id: other)).revision > restored.revision)
}

@Test(.temporaryFolder) func aPullWriteWithAStaleRevisionWritesNothing() async throws {
  let store = try await openStore(at: tempStoreURL("pull-cas"))
  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  #expect(try await answer(store, try #require(try await store.note(id: id)), .stand(base: 3)))
  let read = try #require(try await store.note(id: id))
  try await editNote(store, id, to: "typed during the pull", now: 2)
  let edited = try #require(try await store.note(id: id))

  try await page(store, NoteWrite(id: id, read: read, edit: .rebase(base: 1), copy: nil))
  try await page(store, NoteWrite(id: id, read: read, edit: .remove, copy: nil), resume: 2)
  try await page(
    store,
    NoteWrite(id: id, read: read, edit: .take(.text("server"), base: 4, editedAt: 3), copy: nil),
    resume: 3)
  #expect(try await store.note(id: id) == edited)

  try await page(
    store, NoteWrite(id: id, read: edited, edit: .rebase(base: 1), copy: nil), resume: 4)
  #expect(try await store.note(id: id)?.base == 1)
  try await page(store, NoteWrite(id: id, read: edited, edit: .remove, copy: nil), resume: 5)
  #expect(try await store.note(id: id) == nil)
}

@Test(.temporaryFolder) func aPulledNoteTheStoreLacksIsInsertedCleanOnTheRowsVersionAndEditTime()
  async throws
{
  let store = try await openStore(at: tempStoreURL("pulled-insert"))
  let id = testID()

  try await page(
    store,
    NoteWrite(id: id, read: nil, edit: .take(.text("server"), base: 3, editedAt: 5), copy: nil))
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "server")
  #expect(note.base == 3)
  #expect(note.updatedAt == 5)
  #expect(note.isDirty == false)
}

@Test(.temporaryFolder) func aPulledLockedRowKeepsTheServersBlob() async throws {
  let store = try await openStore(at: tempStoreURL("pulled-locked"))
  let fresh = testID()
  let known = try #require(try await store.note(id: try uploadedNote(store, "known")))
  let held = Data([2, 5])

  try await page(
    store,
    NoteWrite(id: fresh, read: nil, edit: .take(.locked(held), base: 3, editedAt: 5), copy: nil))
  #expect(try await store.note(id: fresh)?.blob == held)
  try await page(
    store,
    NoteWrite(
      id: known.id, read: known, edit: .take(.locked(held), base: 3, editedAt: 5), copy: nil),
    resume: 2)
  #expect(try await store.note(id: known.id)?.blob == held)
}

@Test(.temporaryFolder) func aPulledPlainRowUnlocksALockedCleanNote() async throws {
  let store = try await openStore(at: tempStoreURL("pulled-unlock"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let blob = try makeLockedNoteData("secret", id: id, password: lockPassword).blob
  try await lockNote(store, id, blob: blob, now: 2)
  #expect(try await answer(store, try #require(try await store.note(id: id)), .stand(base: 2)))
  let locked = try #require(try await store.note(id: id))

  try await page(
    store,
    NoteWrite(
      id: id, read: locked, edit: .take(.text("unlocked elsewhere"), base: 3, editedAt: 5),
      copy: nil))
  let note = try #require(try await store.note(id: id))
  #expect(note.isLocked == false)
  #expect(note.text == "unlocked elsewhere")
  #expect(note.blob == nil)
  #expect(note.base == 3)
  #expect(note.updatedAt == 5)
  #expect(note.isDirty == false)
}

@Test(.temporaryFolder) func aPageHoldingTwoRowsForANoteItInsertsLandsBoth() async throws {
  let store = try await openStore(at: tempStoreURL("page-insert-replace"))
  let id = testID()
  let rows = [
    NoteRow(id: id, version: 3, content: .live(try sealed("v3", id: id)), updatedAt: 5),
    NoteRow(id: id, version: 4, content: .live(try sealed("v4", id: id)), updatedAt: 6),
  ]

  try await store.writePullPage(
    writes: try SyncDecisions.pullWrites(local: [:], rows: rows, key: key), resume: 1,
    epoch: "epoch", resync: .none)
  let note = try #require(try await store.note(id: id))
  #expect(note.text == "v4")
  #expect(note.base == 4)
  #expect(note.updatedAt == 6)
}

@Test(.temporaryFolder) func aPageIsOneTransactionARowWriteFailsAndNothingOfItLands() async throws {
  let store = try await openStore(at: tempStoreURL("page-transaction"))
  let other = testID()
  let colliding = testID()
  try await store.createNote(id: colliding, text: "typed", now: 1)
  let server = Edit.take(.text("server"), base: 1, editedAt: 2)

  await #expect(throws: SQLiteError.self) {
    try await store.writePullPage(
      writes: [
        NoteWrite(id: other, read: nil, edit: server, copy: nil),
        NoteWrite(id: colliding, read: nil, edit: server, copy: nil),
      ],
      resume: 9, epoch: "epoch-1", resync: .started(ids: [other]))
  }
  #expect(try await store.note(id: other) == nil)
  #expect(try await store.note(id: colliding)?.text == "typed")
  #expect(try await store.pullPoint() == PullPoint(resume: 0, epoch: nil, isResyncing: false))

  try await store.writePullPage(writes: [], resume: 1, epoch: "epoch-1", resync: .none)
  #expect(try await store.pullPoint() == PullPoint(resume: 1, epoch: "epoch-1", isResyncing: false))
}

@Test(.temporaryFolder) func aPageReadsTheRowsItNamesWithTheirRevisions() async throws {
  let store = try await openStore(at: tempStoreURL("page-rows"))
  let plain = testID()
  let edited = testID()
  let unnamed = testID()
  try await store.createNote(id: plain, text: "plain", now: 1)
  try await store.createNote(id: edited, text: "edited", now: 2)
  try await editNote(store, edited, to: "v2", now: 3)
  try await store.createNote(id: unnamed, text: "not on the page", now: 4)

  let found = try await store.notes(ids: [plain, edited, "missing", plain])
  #expect(Set(found.keys) == [plain, edited])
  #expect(found[plain] == (try await store.note(id: plain)))
  #expect(found[edited] == (try await store.note(id: edited)))
  #expect(try await store.notes(ids: []).isEmpty)
}

@Test(.temporaryFolder) func theSweepMarksExactlyTheCleanUploadedNotesTheWalkNeverReturned()
  async throws
{
  let store = try await openStore(at: tempStoreURL("sweep"))
  let lost = try await uploadedNote(store, "lost")
  let returned = try await uploadedNote(store, "returned")
  let stillDirty = try await uploadedNote(store, "edited offline")
  try await editNote(store, stillDirty, to: "typed", now: 2)
  let tombstone = try await uploadedNote(store, "deleted offline")
  _ = try #require(try await store.deleteNote(id: tombstone, now: 2))
  let neverUploaded = testID()
  try await store.createNote(id: neverUploaded, text: "new", now: 3)

  try await store.writePullPage(
    writes: [], resume: 4, epoch: "epoch-2", resync: .ended(ids: [returned]))

  let lostNote = try #require(try await store.note(id: lost))
  #expect(lostNote.base == 0)
  #expect(lostNote.isDirty)
  #expect(lostNote.text == "lost")
  #expect(try await store.note(id: returned)?.isDirty == false)
  let dirtyNote = try #require(try await store.note(id: stillDirty))
  #expect(dirtyNote.base == 1)
  #expect(dirtyNote.text == "typed")
  let deletedNote = try #require(try await store.note(id: tombstone))
  #expect(deletedNote.isDeleted)
  #expect(deletedNote.base == 1)
  #expect(try await store.note(id: neverUploaded)?.base == 0)
  #expect(try await store.pullPoint() == PullPoint(resume: 4, epoch: "epoch-2", isResyncing: false))
}

@Test(.temporaryFolder) func aOnePageWalkAfterAnInterruptedOneSweepsAgainstItsOwnIds() async throws
{
  let store = try await openStore(at: tempStoreURL("walk-restart"))
  let lost = try await uploadedNote(store, "lost")

  try await store.writePullPage(
    writes: [], resume: 1, epoch: "epoch-1", resync: .started(ids: [lost]))
  #expect(try await store.pullPoint() == PullPoint(resume: 1, epoch: "epoch-1", isResyncing: true))

  try await store.writePullPage(
    writes: [], resume: 1, epoch: "epoch-2", resync: .startedAndEnded(ids: []))
  let note = try #require(try await store.note(id: lost))
  #expect(note.base == 0)
  #expect(note.isDirty)
  #expect(try await store.pullPoint() == PullPoint(resume: 1, epoch: "epoch-2", isResyncing: false))
}

@Test(.temporaryFolder) func aOnePageWalkKeepsTheNotesItsPageReturned() async throws {
  let store = try await openStore(at: tempStoreURL("walk-one-page"))
  let returned = try await uploadedNote(store, "returned")

  try await store.writePullPage(
    writes: [], resume: 1, epoch: "epoch-2", resync: .startedAndEnded(ids: [returned]))
  let note = try #require(try await store.note(id: returned))
  #expect(note.base == 1)
  #expect(note.isDirty == false)
}

@Test(.temporaryFolder) func aPagesIdsAreRememberedUntilTheWalkEnds() async throws {
  let store = try await openStore(at: tempStoreURL("walk-ids"))
  let returned = try await uploadedNote(store, "returned")

  try await store.writePullPage(writes: [], resume: 1, epoch: "epoch-2", resync: .started(ids: []))
  try await store.writePullPage(
    writes: [], resume: 2, epoch: "epoch-2", resync: .continued(ids: [returned]))
  try await store.writePullPage(writes: [], resume: 3, epoch: "epoch-2", resync: .ended(ids: []))
  let note = try #require(try await store.note(id: returned))
  #expect(note.base == 1)
  #expect(note.isDirty == false)
}

@Test(.temporaryFolder) func aNewWalkForgetsTheIdsOfTheWalkItReplaces() async throws {
  let store = try await openStore(at: tempStoreURL("walk-new"))
  let lost = try await uploadedNote(store, "lost")

  try await store.writePullPage(
    writes: [], resume: 1, epoch: "epoch-2", resync: .started(ids: [lost]))
  try await store.writePullPage(
    writes: [], resume: 1, epoch: "epoch-3", resync: .startedAndEnded(ids: []))
  let note = try #require(try await store.note(id: lost))
  #expect(note.base == 0)
  #expect(note.isDirty)
}

@Test(.temporaryFolder) func theListIsNewestEditFirst() async throws {
  let store = try await openStore(at: tempStoreURL("list-order"))
  let older = testID()
  let newer = testID()
  try await store.createNote(id: older, text: "older", now: 1)
  try await store.createNote(id: newer, text: "newer", now: 2)
  #expect(try await store.notes().map(\.id) == [newer, older])
}

@Test(.temporaryFolder) func notesWithOneEditTimeListByTheirID() async throws {
  let store = try await openStore(at: tempStoreURL("list-tie"))
  try await store.createNote(id: "b", text: "second", now: 1)
  try await store.createNote(id: "a", text: "first", now: 1)
  #expect(try await store.notes().map(\.id) == ["a", "b"])
}

/// The store's file through a connection of its own, closed once `work` returns or throws.
@discardableResult
func withFile<T>(_ url: URL, file: SQLiteFile, _ work: (SQLiteDatabase) async throws -> T)
  async throws -> T
{
  let db = try SQLiteDatabase(path: url.path, file: file)
  do {
    let value = try await work(db)
    await db.close()
    return value
  } catch {
    await db.close()
    throw error
  }
}

/// A file as a build before this one left it: `script`'s statements, each ending in a semicolon.
private func writeLegacyStore(name: String, script: String) async throws -> URL {
  let url = try tempStoreURL(name)
  try await withFile(url, file: .mustBeNew) { db in
    try await db.write { tx in
      for statement in script.split(separator: ";").map({
        $0.trimmingCharacters(in: .whitespacesAndNewlines)
      })
      where !statement.isEmpty {
        try tx.execute(SQL(trusted: statement))
      }
    }
  }
  return url
}

private func fileUserVersion(_ url: URL) async throws -> Int {
  try await withFile(url, file: .mustExist) { db in
    let version: Int = try await db.read { tx in try tx.value("PRAGMA user_version") } ?? 0
    return version
  }
}

@Test(.temporaryFolder) func aFreshFileIsStampedWithTheCurrentVersion() async throws {
  let path = try tempStoreURL("fresh")
  _ = try await openStore(at: path)
  #expect(try await fileUserVersion(path) == 1)
}

@Test(.temporaryFolder) func theSchemaRefusesRowsThatBreakTheLockingInvariant() async throws {
  let path = try tempStoreURL("check")
  _ = try await openStore(at: path)
  let columns =
    "INSERT INTO notes (id, text, blob, edited_at, base_version, deleted, dirty, revision) VALUES "
  try await withFile(path, file: .mustExist) { db in
    try await db.write { tx in
      try tx.execute(SQL(trusted: columns + "('ok', 'text', NULL, 1, 0, 0, 1, 1)"))
    }
    let refused = [
      "('x', 'text', X'02', 1, 0, 0, 1, 1)",
      "('y', NULL, NULL, 1, 0, 0, 1, 1)",
      "('z', 'text', NULL, 1, 0, 1, 1, 1)",
    ]
    for row in refused {
      await #expect(throws: SQLiteError.self, "accepted: \(columns)\(row)") {
        try await db.write { tx in try tx.execute(SQL(trusted: columns + row)) }
      }
    }
  }
}

private let preLockingNotes = """
  CREATE TABLE notes (
    id           TEXT PRIMARY KEY,
    text         TEXT NOT NULL,
    deleted      INTEGER NOT NULL,
    base_version INTEGER NOT NULL,
    local_rev    INTEGER NOT NULL,
    synced_rev   INTEGER NOT NULL,
    updated_at   INTEGER NOT NULL
  );
  CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
  INSERT INTO notes VALUES ('a', 'clean', 0, 3, 2, 2, 100);
  INSERT INTO notes VALUES ('b', 'edited offline', 0, 1, 5, 2, 200);
  INSERT INTO notes VALUES ('c', 'tombstone text', 1, 4, 6, 5, 300);
  INSERT INTO notes VALUES ('d', 'tombstone text', 1, 4, 5, 5, 400);

  """

@Test(.temporaryFolder) func aPreLockingFileCarriesAcrossWithItsRowsIntact() async throws {
  let url = try await writeLegacyStore(name: "legacy-prelocking", script: preLockingNotes)
  let store = try await openStore(at: url)

  let clean = try #require(try await store.note(id: "a"))
  #expect(clean.text == "clean")
  #expect(clean.base == 3)
  #expect(clean.isDirty == false)
  #expect(clean.updatedAt == 100)
  let dirty = try #require(try await store.note(id: "b"))
  #expect(dirty.text == "edited offline")
  #expect(dirty.isDirty)
  #expect(dirty.updatedAt == 200)
  let tombstone = try #require(try await store.note(id: "c"))
  #expect(tombstone.isDeleted)
  #expect(tombstone.text == nil)
  #expect(tombstone.isDirty)
  let cleanByTheOldRule = try #require(try await store.note(id: "d"))
  #expect(cleanByTheOldRule.isDeleted)
  #expect(cleanByTheOldRule.isDirty)
  let revisions = [clean.revision, dirty.revision, tombstone.revision, cleanByTheOldRule.revision]
  #expect(revisions == Array(1...4), "a carried row keeps the place it had")
  #expect(try await store.notes().count == 2)
  #expect(try await fileUserVersion(url) == 1)
}

@Test(.temporaryFolder) func aFileAnInterruptedOpenLeftAlteredCarriesItsNotes() async throws {
  let url = try await writeLegacyStore(
    name: "legacy-altered",
    script: """
      CREATE TABLE notes (
        id           TEXT PRIMARY KEY,
        text         TEXT NOT NULL,
        deleted      INTEGER NOT NULL,
        base_version INTEGER NOT NULL,
        local_rev    INTEGER NOT NULL,
        synced_rev   INTEGER NOT NULL,
        updated_at   INTEGER NOT NULL
      );
      ALTER TABLE notes ADD COLUMN locked INTEGER NOT NULL DEFAULT 0;
      ALTER TABLE notes ADD COLUMN blob BLOB;
      CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
      INSERT INTO notes (id, text, deleted, base_version, local_rev, synced_rev, updated_at, locked, blob)
        VALUES ('m', 'kept text', 0, 2, 3, 2, 100, 0, NULL);
      """)
  let store = try await openStore(at: url)

  let carried = try #require(try await store.note(id: "m"))
  #expect(carried.text == "kept text")
  #expect(carried.base == 2)
  #expect(carried.isDirty)
  #expect(carried.updatedAt == 100)
  #expect(try await fileUserVersion(url) == 1)
}

@Test(.temporaryFolder) func theCurrentShapeFileCarriesAcrossWithItsCursorRenamed() async throws {
  let url = try await writeLegacyStore(
    name: "legacy-current",
    script: """
      CREATE TABLE notes (
        id           TEXT PRIMARY KEY,
        text         TEXT,
        deleted      INTEGER NOT NULL,
        base_version INTEGER NOT NULL,
        local_rev    INTEGER NOT NULL,
        synced_rev   INTEGER NOT NULL,
        updated_at   INTEGER NOT NULL,
        locked       INTEGER NOT NULL DEFAULT 0,
        blob         BLOB
      );
      CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
      INSERT INTO notes VALUES ('k', 'clean', 0, 3, 2, 2, 100, 0, NULL);
      INSERT INTO notes VALUES ('m', NULL, 0, 2, 3, 3, 200, 1, X'0201020304');
      INSERT INTO notes VALUES ('t', 'old text', 1, 4, 6, 5, 300, 0, NULL);
      INSERT INTO sync_state VALUES ('cursor', '42');
      INSERT INTO sync_state VALUES ('epoch', 'epoch-9');
      """)
  let store = try await openStore(at: url)

  let clean = try #require(try await store.note(id: "k"))
  #expect(clean.text == "clean")
  #expect(clean.isDirty == false)
  let locked = try #require(try await store.note(id: "m"))
  #expect(locked.isLocked)
  #expect(locked.blob == Data([2, 1, 2, 3, 4]))
  #expect(locked.isDirty == false)
  let tombstone = try #require(try await store.note(id: "t"))
  #expect(tombstone.isDeleted)
  #expect(tombstone.text == nil)
  #expect(tombstone.isDirty)
  #expect(
    try await store.pullPoint() == PullPoint(resume: 42, epoch: "epoch-9", isResyncing: false))
  #expect(try await fileUserVersion(url) == 1)
}

@Test(.temporaryFolder) func aFileStampedByALaterBuildIsRefused() async throws {
  let url = try await writeLegacyStore(name: "later-build", script: "PRAGMA user_version = 2;")
  let refusal = try await #require(throws: LocalStoreError.self) {
    _ = try await openStore(at: url)
  }
  // First: a database nobody closed closes itself some milliseconds after its last reference goes
  #expect(
    !FileManager.default.fileExists(atPath: url.path + "-wal"), "the refused file was left open")
  #expect("\(refusal)".contains("version 2 is newer"), "the open threw \(refusal)")
  #expect(try await fileUserVersion(url) == 2)
}

@Test(.temporaryFolder) func aStoreNothingClosesIsRefusedOutsideAnExitTest() async throws {
  let url = try tempStoreURL("no-exit-test")
  let refusal = try await #require(throws: (any Error).self) {
    _ = try await openStoreInExitTest(at: url)
  }
  #expect("\(refusal)".contains("write openStore(at:)"), "the open threw \(refusal)")
}

@Test func whatATestOpenedIsClosedBeforeItsFolderIsRemoved() async throws {
  let wasThereAtTheClose = Mutex<Bool?>(nil)
  let folder = Mutex<URL?>(nil)
  let trait: TemporaryFolderTrait = .temporaryFolder
  try await trait.provideScope(
    for: try #require(Test.current), testCase: nil
  ) {
    let given = try TemporaryFolder.ofThisTest()
    folder.withLock { $0 = given.url }
    given.atTheTestsEnd {
      let isThere = FileManager.default.fileExists(atPath: given.url.path)
      wasThereAtTheClose.withLock { $0 = isThere }
    }
  }
  #expect(wasThereAtTheClose.withLock { $0 } == true, "nil: the close never ran")
  let url = try #require(folder.withLock { $0 })
  #expect(!FileManager.default.fileExists(atPath: url.path))
}

@Test func theAppsOwnSessionGivesUpAfterTwentyIdleSeconds() {
  #expect(URLSessionNotesAPI.appSession.configuration.timeoutIntervalForRequest == 20)
}

@Test func theAppsOwnSessionKeepsNoCacheAndNoCookies() {
  let configuration = URLSessionNotesAPI.appSession.configuration
  #expect(configuration.urlCache == nil)
  #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
  #expect(configuration.httpCookieStorage == nil)
  #expect(configuration.httpShouldSetCookies == false)
}

@Test func theAppsOwnSessionStoresNoCredentials() {
  #expect(URLSessionNotesAPI.appSession.configuration.urlCredentialStorage == nil)
}

@Test(.temporaryFolder) func aClosedStoreEmptiesItsWriteAheadLogAndTheNextOpenReadsItsNotes()
  async throws
{
  let url = try tempStoreURL("unit")
  let wal = URL(fileURLWithPath: url.path + "-wal")
  let store = try await openStore(at: url)
  try await store.createNote(id: testID(), text: "kept", now: 1)
  #expect(
    FileManager.default.fileExists(atPath: wal.path), "the store wrote no -wal file to begin with")
  await store.close()
  #expect(
    !FileManager.default.fileExists(atPath: wal.path), "the closed store left its -wal file behind")
  #expect(try await openStore(at: url).notes().map(\.text) == ["kept"])
}

@Test(.temporaryFolder) func aFileWithNoRevisionCounterTakesRevisionsAboveEveryRowsOwn()
  async throws
{
  let path = try tempStoreURL("revision-start")
  let id = testID()
  do {
    let store = try await openStore(at: path)
    try await store.createNote(id: id, text: "v1", now: 1)
    for edit in 2...5 { try await editNote(store, id, to: "v\(edit)", now: edit) }
  }
  try await withFile(path, file: .mustExist) { db in
    try await db.write { tx in
      try tx.execute(SQL(trusted: "DELETE FROM sync_state WHERE key = 'revision'"))
    }
  }

  let store = try await openStore(at: path)
  let before = try #require(try await store.note(id: id)).revision
  try await editNote(store, id, to: "after the counter went missing", now: 6)
  #expect(
    try #require(try await store.note(id: id)).revision > before,
    "a file with no revision counter (one an older build wrote) handed out a revision a row already holds: a sync's read made before this write would match the row it leaves and overwrite the edit"
  )
}

@Test(.temporaryFolder) func aPushAnswerAnAppEditBeatIsNeitherCountedNorRecordedAsACopy()
  async throws
{
  let (store, sync, fake) = try await makeUnlockedClient()
  let id = testID()
  try await store.createNote(id: id, text: "first", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.overwriteRow(
    id: id, version: 2, deleted: false, blob: try sealed("from elsewhere", id: id))
  try await editNote(store, id, to: "mine", now: 2)
  await fake.setEditDuringPut { put in
    guard put == id, await (try? store.note(id: id))??.text == "mine" else { return }
    try? await editNote(store, id, to: "typed during the upload", now: 3)
  }

  let beaten = await sync.run()
  #expect(beaten.pushed == 0)
  #expect(beaten.copies == [])

  let landed = await sync.run()
  let copy = try #require(try await store.notes().first { $0.id != id })
  #expect(landed.pushed == 1)
  #expect(landed.copies == [WrittenCopy(noteID: id, serverVersion: 2, copyID: copy.id)])
}

@Test func aTestsTemporaryFolderIsGoneAndItsStoreClosedOnceItReturnsOrThrows() async throws {
  struct Thrown: Error {}
  let test = try #require(Test.current)
  let trait: TemporaryFolderTrait = .temporaryFolder
  for error in [nil, Thrown()] {
    let made = Mutex<(folder: URL, store: LocalStore)?>(nil)
    do {
      try await trait.provideScope(for: test, testCase: nil) {
        let store = try await openStore(at: tempStoreURL("left"))
        let folder = try TemporaryFolder.ofThisTest().url
        made.withLock { $0 = (folder, store) }
        if let error { throw error }
      }
      #expect(error == nil, "what the test threw was lost")
    } catch is Thrown {}
    let (folder, store) = try #require(made.withLock { $0 })
    #expect(!FileManager.default.fileExists(atPath: folder.path), "\(folder.path) was left behind")
    await #expect(throws: SQLiteError.self, "the store was left open") { try await store.notes() }
  }
}

@Test func aStoreOpenedWithNoTemporaryFolderNamesTheTraitToWrite() async throws {
  let refusal = try #require(throws: (any Error).self) { try tempStoreURL("nowhere") }
  #expect("\(refusal)".contains("@Test(.temporaryFolder)"), "refused with \(refusal)")
}
