import CryptoKit
import Foundation
import NotesLog
import NotesSyncTestSupport
import OneSQLite
import Synchronization
import Testing

@testable import NotesAPI
@testable import NotesCrypto
@testable import NotesSync

private let key = NotesCrypto.makeMasterKey()
private let serverID = "server-id"
private let lockPassword: Password = "lock password 12"

private func sealed(_ text: String, id: String = serverID, under key: SymmetricKey = key) throws
  -> Data
{
  try NotesCrypto.encryptNote(text, id: id, key: key)
}

private func makeNote(
  id: String = serverID, body: StoredNote.Body = .living(.text("local")),
  revision: Int = 7
) throws -> StoredNote {
  StoredNote(
    id: id, body: body, updatedAt: 100, base: try saved(["e1": 2]), waiting: .edited, sent: [],
    typedCopy: nil, revision: revision)
}

/// The nth version a server gave in one start; the version 0 is that of a note never uploaded.
private func v(_ number: Int) throws -> SavedVersions {
  try number == 0 ? .none : saved(["e1": number])
}

extension StoredNote {
  var text: String? { note?.text }
  var blob: LockedNote? { note?.blob }
  var isLocked: Bool { note?.isLocked == true }
  var isDeleted: Bool { body == .deleted }
  var isWaiting: Bool { waiting != .no }
}

private func page(epoch: String, ids: [String] = ["a"], next: Int = 9, more: Bool) throws
  -> ChangesResponse
{
  ChangesResponse(
    epoch: epoch,
    notes: try ids.map {
      NoteRow(id: $0, versions: try saved(["e1": 1]), content: .live(Data()), updatedAt: 1)
    },
    next: next, hasMore: more)
}

private let afterFirstPage = PullPoint(resume: 1, epoch: "e1", isWalking: true)
private let settled = PullPoint(resume: 5, epoch: "e1", isWalking: false)

@Test func aPullBeginsWhereTheLastOneOfItsEpochEndedAndElseAtZero() {
  for point in [settled, afterFirstPage] {
    #expect(SyncDecisions.firstSince(epoch: "e1", point: point) == point.resume)
    #expect(SyncDecisions.firstSince(epoch: "e2", point: point) == 0)
  }
  #expect(SyncDecisions.firstSince(epoch: "e1", point: nil) == 0)
}

@Test func aPageThatStandsStillIsRefusedOnlyWhereItSaysThatMoreFollows() throws {
  #expect(
    try SyncDecisions.plan(for: page(epoch: "e1", next: 0, more: true), since: 0, point: nil)
      == .doesNotGoOn)
  #expect(
    try SyncDecisions.plan(
      for: page(epoch: "e1", next: 1, more: true), since: 1, point: afterFirstPage)
      == .doesNotGoOn)
  #expect(
    try SyncDecisions.plan(
      for: page(epoch: "e1", next: 2, more: true), since: 1, point: afterFirstPage)
      == .apply(WalkPage(ids: ["a"], isFirst: false, isLast: false)))
  #expect(
    try SyncDecisions.plan(for: page(epoch: "e1", next: 5, more: false), since: 5, point: settled)
      == .apply(nil))
}

/// The server answers the seq of the page's last row, which is past the point asked from, or that point.
@Test func aPageThatEndsBehindThePointItWasAskedFromIsNotApplied() throws {
  for more in [true, false] {
    for point in [settled, afterFirstPage] {
      #expect(
        try SyncDecisions.plan(for: page(epoch: "e1", next: 4, more: more), since: 5, point: point)
          == .doesNotGoOn)
    }
    #expect(
      try SyncDecisions.plan(for: page(epoch: "e2", next: -1, more: more), since: 0, point: settled)
        == .doesNotGoOn)
  }
}

@Test func theFirstPageOfANewEpochStartsTheWalkOrEndsItWhenThePageIsTheLast() throws {
  #expect(
    try SyncDecisions.plan(for: page(epoch: "e1", more: true), since: 0, point: nil)
      == .apply(WalkPage(ids: ["a"], isFirst: true, isLast: false)))
  #expect(
    try SyncDecisions.plan(for: page(epoch: "e2", more: false), since: 0, point: settled)
      == .apply(WalkPage(ids: ["a"], isFirst: true, isLast: true)))
}

@Test func anOrdinaryPageIsNoWalk() throws {
  #expect(
    try SyncDecisions.plan(for: page(epoch: "e1", more: false), since: 5, point: settled)
      == .apply(nil))
  #expect(
    try SyncDecisions.plan(for: page(epoch: "e1", more: true), since: 5, point: settled)
      == .apply(nil))
}

@Test func aPendingWalkContinuesWithAMorePageAndEndsWithTheLastOne() throws {
  #expect(
    try SyncDecisions.plan(for: page(epoch: "e1", more: true), since: 1, point: afterFirstPage)
      == .apply(WalkPage(ids: ["a"], isFirst: false, isLast: false)))
  #expect(
    try SyncDecisions.plan(for: page(epoch: "e1", more: false), since: 1, point: afterFirstPage)
      == .apply(WalkPage(ids: ["a"], isFirst: false, isLast: true)))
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

/// A refused note whose id is its title.
private func refused(_ title: String) -> Refusals.Living {
  .init(id: title, name: .titled(title))
}

private func statusCases() throws -> [(end: SyncEnd?, refusals: Refusals, status: SyncStatus)] {
  let keychain =
    "Notes can't read its key in the Keychain. Unlock the device. Notes will try again."
  let keyring =
    "The server's password record is damaged. "
    + "Notes can't sync, lock, unlock or change a password until it is repaired."
  let server = "Notes couldn't sync. The server had a problem. Notes will try again."
  let untrusted =
    "Notes couldn't sync. The server's identity couldn't be verified. Notes will try again."
  let couldNot = "Notes couldn't sync. Notes will try again."
  let tooLarge = SyncStatus.failed("“Big” is too large to sync. Shorten it or split it.")
  let rejected = SyncStatus.failed("“Bad” couldn't sync. Copy its text into a new note.")
  let big = Refusals(tooLarge: refused("Big"))
  let bad = Refusals(rejected: refused("Bad"))
  let both = Refusals(tooLarge: refused("Big"), rejected: refused("Bad"))
  let undecryptable = SyncStatus.failed(
    "A note last edited yesterday couldn't be decrypted. Notes can't sync until it is repaired. What you write stays on this device."
  )
  return [
    (nil, Refusals(), .idle),
    (.offline, Refusals(), .idle),
    (nil, big, tooLarge),
    (nil, bad, rejected),
    (nil, both, tooLarge),
    (nil, Refusals(tooLarge: refused("Big"), deletedID: "Gone"), tooLarge),
    (nil, Refusals(rejected: refused("Bad"), deletedID: "Gone"), rejected),
    (nil, Refusals(deletedID: "Gone"), .failed("A deleted note couldn't sync.")),
    (.offline, Refusals(deletedID: "Gone"), .failed("A deleted note couldn't sync.")),
    (.offline, big, tooLarge),
    (.offline, bad, rejected),
    (.noKeyOnDevice, Refusals(), .needsUnlock),
    (.serverWithoutTheNotes(.anotherKeyring), big, .serverWithoutTheNotes(.anotherKeyring)),
    (.keychainUnreadable, Refusals(), .failed(keychain)),
    (.keychainUnreadable, big, .failed(keychain)),
    (.keyringUnusable(why: "a keyring of format 2"), Refusals(), .failed(keyring)),
    (.keyringUnusable(why: "a keyring of format 2"), big, .failed(keyring)),
    (.serverProblem, Refusals(), .retrying(server)),
    (.serverProblem, big, .retrying(server)),
    (.untrustedServer, Refusals(), .failed(untrusted)),
    (.untrustedServer, big, .failed(untrusted)),
    (.cantSync, Refusals(), .retrying(couldNot)),
    (.cantSync, big, .retrying(couldNot)),
    (
      .undecryptable(id: serverID, versions: try saved(["e1": 3]), editedAt: 55), Refusals(),
      undecryptable
    ),
    (
      .undecryptable(id: serverID, versions: try saved(["e1": 3]), editedAt: 55), big, undecryptable
    ),
  ]
}

@Test(arguments: try statusCases())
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
  (.refusedAnswer(.tooLarge(most: 1, came: 2)), .serverProblem),
  (.untrustedServer(code: -1202), .untrustedServer),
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

@Test(.temporaryFolder) func aNoteLeftOnBothVersionsIsPushedAgainOnceHoweverOftenTheServerMoves()
  async throws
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
  let note = try #require(try await store.storedNote(id: id))
  #expect(
    try note.base == v(3), "the note stands on version \(note.base), not on the server's third")
  #expect(note.isWaiting, "what the second push left waiting went up in the same sync")
  #expect(
    await fake.putCalls().filter { $0 == id }.count == 3,
    "the first upload and two pushes, the second of the note on both versions")
}

@Test(.temporaryFolder) func aSyncDatesItsSentenceInTheCalendarItWasGiven() async throws {
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let id = testID()
  await fake.saveElsewhere(
    id: id, blob: try sealed("opaque", id: id, under: NotesCrypto.makeMasterKey()))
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
      == .failed(
        "A note last edited 2 days ago couldn't be decrypted. Notes can't sync until it is repaired. What you write stays on this device."
      ))
  #expect(
    try await status(in: eastern)
      == .failed(
        "A note last edited yesterday couldn't be decrypted. Notes can't sync until it is repaired. What you write stays on this device."
      ))
}

@Test func theUndecryptableSentenceIsWordedInTheLocalesLanguage() {
  let sentence =
    "A note last edited 2 days ago couldn't be decrypted. Notes can't sync until it is repaired. What you write stays on this device."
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
      == "A note last edited yesterday couldn't be decrypted. Notes can't sync until it is repaired. What you write stays on this device."
  )
  #expect(
    SyncMessages.undecryptable(editedAt: editedAt, now: now, locale: english, calendar: far)
      == "A note last edited 2 days ago couldn't be decrypted. Notes can't sync until it is repaired. What you write stays on this device."
  )
}

@Test func theUndecryptableSentenceDatesTheRowsEditTimeInMilliseconds() {
  let editedAt = 3_153_600_000
  #expect(
    SyncMessages.undecryptable(
      editedAt: editedAt, now: editedAt + day, locale: english, calendar: utcCalendar)
      == "A note last edited yesterday couldn't be decrypted. Notes can't sync until it is repaired. What you write stays on this device."
  )
}

@Test func aRefusalKeepsTheFirstNoteOfItsKindAndLeavesTheOtherKindAlone() {
  let (big, bad, later) = (refused("Big"), refused("Bad"), refused("Later"))
  let both = Refusals(tooLarge: big, rejected: bad)

  #expect(Refusals().refusing(.tooLarge, .living(big)) == Refusals(tooLarge: big))
  #expect(Refusals().refusing(.badRequest, .living(bad)) == Refusals(rejected: bad))
  #expect(both.refusing(.tooLarge, .living(later)) == both)
  #expect(both.refusing(.badRequest, .living(later)) == both)
  #expect(Refusals(rejected: bad).refusing(.tooLarge, .living(big)) == both)
}

/// The delete's sentence is still there once the server took the text: a later run says of the two what stands then.
@Test(arguments: [NotesAPIError.tooLarge, .badRequest], [NotesAPIError.tooLarge, .badRequest])
func aRefusedDeleteIsKeptBesideARefusedTextWhicheverWasFirst(
  ofTheDelete: NotesAPIError, ofTheText: NotesAPIError
) throws {
  let (text, later) = (refused("Text"), refused("Later"))
  let deleted = Refusals.Refused(try makeNote(id: "Deleted", body: .deleted))
  try #require(deleted == .deleted(id: "Deleted"))
  let wanted =
    ofTheText == .tooLarge
    ? Refusals(tooLarge: text, deletedID: deleted.id)
    : Refusals(rejected: text, deletedID: deleted.id)

  let deleteFirst = try #require(
    Refusals().refusing(ofTheDelete, deleted)?.refusing(ofTheText, .living(text)))
  let textFirst = try #require(
    Refusals().refusing(ofTheText, .living(text))?.refusing(ofTheDelete, deleted))
  for both in [deleteFirst, textFirst] {
    #expect(both == wanted)
    #expect(both.refusing(ofTheText, .living(later)) == wanted)
    #expect(both.refusing(ofTheDelete, .deleted(id: "Later deleted")) == wanted)
    var accepted = both
    accepted.forget(text.id)
    #expect(accepted == Refusals(deletedID: deleted.id))
    accepted.keep(only: [text.id])
    #expect(accepted == Refusals())
  }
}

/// A sync puts a note again in each of its runs.
@Test func aRefusalIsOfTheLastAnswerToItsNoteAndEndsOnceTheNoteWaitsNoMore() {
  let (big, bad) = (refused("Big"), refused("Bad"))
  let shortened = Refusals.Living(id: big.id, name: .titled("Shorter"))
  let both = Refusals(tooLarge: big, rejected: bad)

  #expect(
    both.refusing(.tooLarge, .living(shortened)) == Refusals(tooLarge: shortened, rejected: bad))
  #expect(Refusals(tooLarge: big).refusing(.badRequest, .living(big)) == Refusals(rejected: big))
  var refusals = both
  refusals.forget("Another")
  #expect(refusals == both)
  refusals.forget(bad.id)
  #expect(refusals == Refusals(tooLarge: big))
  refusals = both
  refusals.keep(only: [bad.id, "Another"])
  #expect(refusals == Refusals(rejected: bad))
}

/// The note was never uploaded, so its delete leaves no row to put.
@Test(.temporaryFolder) func aRefusedNoteThatIsGoneBeforeItsNextPutIsNamedByNoSentence()
  async throws
{
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: key))
  let (store, sync) = try await makeClient(fake: fake, key: key)
  let id = testID()
  try await store.createNote(id: id, text: "Big", now: 2)
  await fake.setPutError(id: id, error: .tooLarge)
  let first = await sync.run(after: Refusals())
  try #require(first.refusals == Refusals(tooLarge: .init(id: id, name: .titled("Big"))))

  // Put first, and the note is among the waiting ones by then
  try await store.createNote(id: testID(), text: "before it", now: 1)
  await fake.beforePut(1) { _ = try? await deleteNote(store, id, now: 3) }
  let second = await sync.run(after: first.refusals)
  try #require(try await store.storedNote(id: id) == nil, "the note is there still")
  #expect(second.refusals == Refusals())
  #expect(second.status == .idle, "the sentence names a note that is not there")
}

@Test(arguments: [
  NotesAPIError.network, .serverError(500), .badResponse, .cancelled,
  .refusedAnswer(.tooLarge(most: 1, came: 2)), .untrustedServer(code: -1202),
])
func anErrorThatIsNoNotesOwnRefusalEndsTheSync(error: NotesAPIError) {
  #expect(
    Refusals(tooLarge: refused("Big"), rejected: refused("Bad")).refusing(
      error, .living(refused("Third"))) == nil)
}

@Test func aRefusedNoteIsNamedByItsTitleAndALockedOneByItsEditTime() throws {
  let locked = try makeNote(
    body: .living(.locked(try makeLockedNote("secret", password: lockPassword).blob)))
  #expect(
    try RefusedNote(#require(makeNote(body: .living(.text("# Trip **plan**"))).note))
      == .titled("Trip plan"))
  #expect(try RefusedNote(#require(locked.note)) == .locked(editedAt: locked.updatedAt))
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

@Test func aKeyringOfAnotherKeyIsOfAServerWithoutTheNotesAndOneOfThisKeyPasses() throws {
  let other = try makeKeyringData(key: NotesCrypto.makeMasterKey())
  #expect(
    SyncDecisions.keyringCheck(blob: other, key: key) == .serverWithoutTheNotes(.anotherKeyring))
  #expect(SyncDecisions.keyringCheck(blob: try makeKeyringData(key: key), key: key) == nil)
}

@Test func anUnreadableKeyringIsUnusableAndSaysNothingOfTheServersNotes() throws {
  let fields: LogLine = "a JSON object of format, keyID, kdf, iterations, salt and sealed"
  let noObject = NotesCrypto.Error.unsupportedBlobFormat(
    found: "a keyring that is no JSON object", reads: fields)
  #expect(
    SyncDecisions.keyringCheck(blob: Data([1, 2, 3]), key: key)
      == .keyringUnusable(why: "\(noObject)"))
  var otherFormat = try #require(
    JSONSerialization.jsonObject(with: try makeKeyringData(key: key)) as? [String: Any],
    "the keyring fixture is a JSON object")
  otherFormat["format"] = 2
  let another = NotesCrypto.Error.unsupportedBlobFormat(found: "a keyring of format 2", reads: "1")
  #expect(
    SyncDecisions.keyringCheck(
      blob: try JSONSerialization.data(withJSONObject: otherFormat), key: key)
      == .keyringUnusable(why: "\(another)"))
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
  #expect(title("\u{2028}\u{B}\u{3000}first\u{2029}second") == "first")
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

/// The marker that stays shows where the reading of the line ended.
@Test func aTitleIsReadNoFurtherIntoItsLineThanAsked() throws {
  func title(_ text: String, _ most: Int) -> RefusedNote {
    let (title, lineGoesOn) = Note.beginningOfTitle(of: text, readingOfItsLine: most)
    return .titled(title, lineGoesOn: lineGoesOn)
  }
  #expect(title("\n  **plan** of a trip\nbody", 6) == .titled("**plan", lineGoesOn: true))
  #expect(title("\n  **plan** of a trip\nbody", 8) == .titled("plan", lineGoesOn: true))
  #expect(title("**plan**\nbody", 8) == .titled("plan"))
  #expect(title("**plan**", 8) == .titled("plan"))
  #expect(title("e\u{301}\u{302}", 2) == .titled("e\u{301}", lineGoesOn: true))
  let mostRead = RefusedNote.mostReadOfALine
  let line = "**\(String(repeating: "x", count: mostRead - 4))**"
  let read = RefusedNote(try #require(makeNote(body: .living(.text(line + "x"))).note))
  let isReadToTheBound =
    read == .titled(String(line.dropFirst(2).dropLast(2)), lineGoesOn: true)
  #expect(isReadToTheBound)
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
  await fake.saveElsewhere(
    id: id, blob: try sealed("server text", id: id))
  let currentUpdatedAt = try #require(await fake.row(id: id)?.updatedAt)
  try await editNote(store, id, to: "local text", now: 2)

  #expect(await sync.syncNow() == .idle)
  let original = try #require(try await store.storedNote(id: id))
  #expect(original.text == "local text")
  #expect(try original.base == v(3))
  #expect(!original.isWaiting)
  let copyID = try #require(try await store.notes().map(\.id).first { $0 != id })
  let copy = try #require(try await store.storedNote(id: copyID))
  #expect(copyID == copyID.lowercased())
  #expect(copy.text == "Conflicted copy of “local text”, 2023-11-15 07:13\n\nserver text")
  #expect(try copy.base == v(1))
  #expect(!copy.isWaiting)
  #expect(copy.updatedAt == currentUpdatedAt)

  #expect(
    try NotesCrypto.decryptNote(try #require(await fake.row(id: id)?.blob), id: id, key: key)
      == "local text")
  #expect(
    try NotesCrypto.decryptNote(
      try #require(await fake.row(id: copyID)?.blob), id: copyID, key: key) == copy.text)
}

@Test(.temporaryFolder) func conflictEditedDeletedLocalTextWinsAndUndeletes() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  let id = testID()
  try await store.createNote(id: id, text: "original", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.saveElsewhere(id: id, blob: nil)
  try await editNote(store, id, to: "local text", now: 2)

  #expect(await sync.syncNow() == .idle)
  let note = try #require(try await store.storedNote(id: id))
  #expect(note.text == "local text")
  #expect(try note.base == v(3))
  #expect(!note.isWaiting)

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
    await fake.saveElsewhere(
      id: id, blob: try sealed("note \(index)", id: id))
  }
  #expect(await firstSync.syncNow() == .idle)
  let resumeAfterFirst = try #require(try await firstStore.pullPoint()).resume
  #expect(resumeAfterFirst == 3)

  let reopened = try await openStore(at: path)
  let lateID = testID()
  await fake.saveElsewhere(
    id: lateID, blob: try sealed("late", id: lateID))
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
  try await store.createNote(id: newerID, text: "old text", now: 1)
  #expect(await sync.syncNow() == .idle)
  let old = await fake.copy()
  try await editNote(store, newerID, to: "v2 text", now: 2)
  try await store.createNote(id: lostID, text: "lost note", now: 3)
  #expect(await sync.syncNow() == .idle)

  await fake.restore(old)

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.storedNote(id: newerID)?.text == "v2 text")
  #expect(
    try await store.notes().allSatisfy { !$0.isWaiting },
    "the sync that found the restore left a note waiting")
  #expect(try await store.pullPoint()?.isWalking == false)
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
  await fake.saveElsewhere(
    id: id, blob: try sealed("opaque", id: id, under: NotesCrypto.makeMasterKey()))

  #expect(
    await sync.syncNow()
      == .failed(
        "A note last edited 2 days ago couldn't be decrypted. Notes can't sync until it is repaired. What you write stays on this device."
      ))
  #expect(try await store.pullPoint() == nil)
  #expect(await fake.changeCalls() == [0])
}

@Test(.temporaryFolder) func aMultipageResyncClearsItsPendingFlagWhenItFinishes() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  await fake.setMaxPageSize(1)
  for index in 0..<2 {
    let id = testID()
    await fake.saveElsewhere(
      id: id, blob: try sealed("row \(index)", id: id))
  }

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.pullPoint() == PullPoint(resume: 2, epoch: "e1", isWalking: false))
}

@Test(.temporaryFolder) func anOrdinaryPageMovesTheResumePointAndLeavesNoWalkPending() async throws
{
  let (store, sync, fake) = try await makeUnlockedClient()
  let id = testID()
  await fake.saveElsewhere(id: id, blob: try sealed("pulled", id: id))

  #expect(await sync.syncNow() == .idle)
  #expect(try await store.pullPoint() == PullPoint(resume: 1, epoch: "e1", isWalking: false))
}

@Test(.temporaryFolder) func aServerProblemFailsTheSyncAndTheNoteStillWaits() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  let id = testID()
  try await store.createNote(id: id, text: "kept", now: 1)
  await fake.setPutError(id: id, error: .serverError(500))

  #expect(
    await sync.syncNow()
      == .retrying("Notes couldn't sync. The server had a problem. Notes will try again."))
  let note = try #require(try await store.storedNote(id: id))
  #expect(note.isWaiting)
  #expect(try note.base == v(0))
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
  let older = "bbbbbbbb-0000-4000-8000-000000000000"
  let newer = "aaaaaaaa-0000-4000-8000-000000000000"
  try await store.createNote(id: older, text: "older", now: 1)
  try await store.createNote(id: newer, text: "newer", now: 2)

  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == [older, newer])
}

@Test(.temporaryFolder) func notesWithOneEditTimeArePushedByTheirID() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  let first = "aaaaaaaa-0000-4000-8000-000000000000"
  let second = "bbbbbbbb-0000-4000-8000-000000000000"
  try await store.createNote(id: second, text: "second", now: 1)
  try await store.createNote(id: first, text: "first", now: 1)

  #expect(await sync.syncNow() == .idle)
  #expect(await fake.putCalls() == [first, second])
}

@Test(.temporaryFolder) func aKeyringOfAnotherKeyEndsTheSyncBeforeItSentAnything() async throws {
  let fake = FakeNotesAPI()
  await fake.setKeyring(try makeKeyringData(key: NotesCrypto.makeMasterKey()))
  let (store, sync) = try await NotesSyncTestSupport.makeClient(fake: fake, key: key)
  try await store.createNote(id: testID(), text: "kept", now: 1)

  #expect(await sync.syncNow() == .serverWithoutTheNotes(.anotherKeyring))
  #expect(await fake.putCalls() == [])
  #expect(await fake.changeCalls() == [])
}

@Test(.temporaryFolder) func noKeyringOnTheServerEndsTheSyncBeforeItSentAnything() async throws {
  let fake = FakeNotesAPI()
  let (store, sync) = try await NotesSyncTestSupport.makeClient(fake: fake, key: key)
  try await store.createNote(id: testID(), text: "kept", now: 1)

  #expect(await sync.syncNow() == .serverWithoutTheNotes(.noKeyring))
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
  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    throw DiskFailure()
  }
  func keyring() async throws -> KeyringRead { throw DiskFailure() }
  func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
    -> PutKeyringOutcome
  {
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

  func keyring() async throws -> KeyringRead {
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
  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    try await fake.putNote(
      id: id, base: base, sameAsBase: sameAsBase, content: content, epoch: epoch)
  }
  func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
    -> PutKeyringOutcome
  {
    try await fake.putKeyring(baseVersion: baseVersion, blob: blob, epoch: epoch)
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
  func keyring() async throws -> KeyringRead { try await fake.keyring() }
  func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
    -> PutKeyringOutcome
  {
    try await fake.putKeyring(baseVersion: baseVersion, blob: blob, epoch: epoch)
  }

  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    if await fake.row(id: id) != nil {
      arrived += 1
      let text = arrived % 2 == 0 ? "server one" : "server two"
      await fake.saveElsewhere(
        id: id, blob: try NotesCrypto.encryptNote(text, id: id, key: key))
    }
    return try await fake.putNote(
      id: id, base: base, sameAsBase: sameAsBase, content: content, epoch: epoch)
  }
}

@Test(.temporaryFolder) func aLocalFailureEndsTheSyncRetrying() async throws {
  let store = try await openStore(at: tempStoreURL("unit"))
  let sync = Sync(
    store: store, api: FailingAPI(), locale: english, calendar: utcCalendar, now: { testNow },
    masterKey: { key })

  #expect(await sync.syncNow() == .retrying("Notes couldn't sync. Notes will try again."))
}

@Test(.temporaryFolder) func aNewNoteStartsNeverUploadedAndWaitingAtTheCallersEditTime()
  async throws
{
  let store = try await openStore(at: tempStoreURL("create"))
  let id = testID()
  try await store.createNote(id: id, text: "first", now: 5)
  let note = try #require(try await store.storedNote(id: id))
  #expect(note.text == "first")
  #expect(try note.base == v(0))
  #expect(note.isWaiting)
  #expect(note.updatedAt == 5)
}

@Test(.temporaryFolder) func aTextWriteMovesTheEditTime() async throws {
  let store = try await openStore(at: tempStoreURL("edit-time"))
  let id = testID()
  try await store.createNote(id: id, text: "first", now: 5)
  try await editNote(store, id, to: "second", now: 6)
  #expect(try await store.storedNote(id: id)?.updatedAt == 6)
}

/// A row with nothing waiting on version 3, edited at 100, that a pull left with "pulled" while an editor showed another text.
private func storeWithAPulledRow(at path: URL) async throws -> (
  store: LocalStore, note: StoredNote
) {
  let store = try await openStore(at: path)
  let id = testID()
  let pulled = NoteWrite.insert(
    id: id, .text("pulled"), base: try v(3), editedAt: 1_700_000_000_000)
  try await page(store, pulled)
  return (store, try #require(try await store.storedNote(id: id)))
}

@Test(.temporaryFolder) func anEditTypedOverAnotherTextThanTheRowsKeepsBothAndBothWait()
  async throws
{
  let (store, pulled) = try await storeWithAPulledRow(at: tempStoreURL("typed-over-another"))
  let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))

  let answer = try await store.writeEdit(
    id: pulled.id, .plain("# shown, typed"), typedOver: .text("shown"), bringsBack: false, now: 9,
    timeZone: tokyo)

  let note = try #require(try await store.storedNote(id: pulled.id))
  #expect(note.text == "# shown, typed")
  #expect(try note.base == v(3), "the note left the version its row stood on")
  #expect(note.isWaiting)
  #expect(note.updatedAt == 9)
  let others = try await store.notes().filter { $0.id != pulled.id }
  let copyID = try #require(others.first).id
  let copy = try #require(try await store.storedNote(id: copyID))
  #expect(others.count == 1)
  #expect(
    answer == .written(try #require(note.note), under: nil, replacedIn: copy.id))
  #expect(copy.text == "Conflicted copy of “shown, typed”, 2023-11-15 07:13\n\npulled")
  #expect(
    copy.updatedAt == pulled.updatedAt, "the copy is dated by another time than the row's edit")
  #expect(try copy.base == v(0))
  #expect(copy.isWaiting)
  #expect(
    Set([copy.revision, note.revision, pulled.revision]).count == 3,
    "an app write took a revision that is not its own: a sync's answer could land over it")
}

extension SQLiteError {
  /// Of a trigger that a test made to refuse a write, the words that the test gave it. Nil for an error of any other kind.
  var wordsOfTheConstraint: String? {
    guard case .constraint(let failure) = self else { return nil }
    return failure.message
  }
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

  let refusal = await #expect(throws: SQLiteError.self) {
    try await store.writeEdit(
      id: pulled.id, .plain("typed"), typedOver: .text("shown"), bringsBack: false, now: 9,
      timeZone: .gmt)
  }
  #expect(refusal?.wordsOfTheConstraint == "refused")
  #expect(
    try await store.notes() == [pulled.note], "the edit landed without the copy of what it replaced"
  )
}

/// The text tells whether a row moved: its version and its revision do not.
@Test(.temporaryFolder) func anEditTypedOverTheTextTheRowHoldsMakesNoCopyWhateverVersionItMovedTo()
  async throws
{
  let (store, pulled) = try await storeWithAPulledRow(at: tempStoreURL("typed-over-its-own"))
  try #require(
    try await store.writeEdit(
      id: pulled.id, .plain("typed"), typedOver: .text("pulled"), bringsBack: false, now: 9,
      timeZone: .gmt
    ).isInPlace)
  let sent = try #require(try await store.storedNote(id: pulled.id))
  try #require(try await answer(store, sent, .accepted(on: v(4))))

  #expect(
    try await store.writeEdit(
      id: pulled.id, .plain("typed on"), typedOver: .text("typed"), bringsBack: false, now: 10,
      timeZone: .gmt
    ).isInPlace)
  #expect(try await store.notes().map(\.text) == ["typed on"])
  #expect(try await store.storedNote(id: pulled.id)?.base == v(4))
}

@Test(.temporaryFolder) func anEditThatLeftNoTextKeepsWhatTheRowHeldInACopy() async throws {
  let (store, pulled) = try await storeWithAPulledRow(at: tempStoreURL("typed-to-nothing"))
  let answer = try await store.writeEdit(
    id: pulled.id, .plain(""), typedOver: .text("shown"), bringsBack: false, now: 9, timeZone: .gmt)
  guard case .written(let note, _, replacedIn: let copy?) = answer else {
    throw DidNot("the edit over another text than the row's ended \(answer)")
  }
  #expect(note.text == "")
  #expect(try await store.note(id: copy)?.text?.hasSuffix("\n\npulled") == true)
}

@Test(.temporaryFolder) func anEditThatLeavesTheTextTheRowHoldsAlreadyMakesNoCopy() async throws {
  let (store, pulled) = try await storeWithAPulledRow(at: tempStoreURL("typed-the-same"))
  #expect(
    try await store.writeEdit(
      id: pulled.id, .plain("pulled"), typedOver: .text("pulle"), bringsBack: false, now: 9,
      timeZone: .gmt
    ).isInPlace)
  #expect(try await store.notes().map(\.text) == ["pulled"])
}

/// What is typed on goes into the one copy while nobody wrote that, and into another once somebody did.
@Test(.temporaryFolder) func whatIsTypedIntoALockedNoteGoesIntoOneCopyDatedByTheLockAndWaits()
  async throws
{
  let store = try await openStore(at: tempStoreURL("typed-into-locked"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let blob = try makeLockedNote("secret", password: lockPassword).blob
  try await lockNote(store, id, blob: blob, now: 1_700_000_000_000)
  let locked = try #require(try await store.storedNote(id: id))
  func typed(_ text: String, over held: String) async throws -> String {
    let answer = try await store.writeEdit(
      id: id, .plain(text), typedOver: .text(held), bringsBack: true,
      now: 9, timeZone: .gmt)
    return try #require(answer.copy, "the edit over the lock ended \(answer)")
  }

  let first = try await typed("# typed", over: "secret")
  let row = try #require(try await store.storedNote(id: first))
  #expect(row.text == "Conflicted copy of “typed”, 2023-11-14 22:13\n\n# typed")
  #expect(row.updatedAt == locked.updatedAt)
  #expect(try row.base == v(0))
  #expect(row.isWaiting)
  try #require(try await answer(store, row, .accepted(on: v(1))))

  let second = try await typed("typed on", over: "# typed")
  #expect(second == first)
  let rewritten = try #require(try await store.storedNote(id: first))
  #expect(rewritten.text == "Conflicted copy of “typed”, 2023-11-14 22:13\n\ntyped on")
  #expect(try rewritten.base == v(1))
  #expect(rewritten.isWaiting)
  #expect(
    Set([rewritten.revision, row.revision, locked.revision]).count == 3,
    "an app write took a revision that is not its own: a sync's answer could land over it")

  try await editNote(store, first, to: "the user's own", now: 10)
  let third = try await typed("typed further", over: "typed on")
  #expect(third != first, "the edit was written over what the user made of the copy")
  #expect(try await store.storedNote(id: first)?.text == "the user's own")
  let after = try #require(try await store.storedNote(id: id))
  #expect(after.note == locked.note, "the edits touched the locked row")
  #expect(after.revision == locked.revision)
  #expect(after.typedCopy?.id == third)
}

/// A copy to which the person gave another name, or whose name they took away, is theirs, whatever stands under its line. So
/// is one of a row whose build kept no word of what it wrote.
@Test(
  .temporaryFolder,
  arguments: [
    "My own name\n\ntyped", "Conflicted copy of “my own name”, 2023-11-14 22:13\n\ntyped", nil,
  ])
func aCopyWhoseHeadingLineThePersonChangedIsTheirsAndTypingGoesOnInAnother(theirs: String?)
  async throws
{
  let path = try tempStoreURL("renamed-copy")
  let store = try await openStore(at: path)
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  try await lockNote(
    store, id, blob: makeLockedNote("secret", password: lockPassword).blob, now: 1_700_000_000_000)
  func typed(_ text: String, over held: String) async throws -> String {
    let answer = try await store.writeEdit(
      id: id, .plain(text), typedOver: .text(held), bringsBack: true, now: 9, timeZone: .gmt)
    return try #require(answer.copy, "the edit over the lock ended \(answer)")
  }
  let first = try await typed("typed", over: "secret")
  if let theirs {
    try await editNote(store, first, to: theirs, now: 10)
  } else {
    try await withFile(path, file: .mustExist) { db in
      try await db.write { tx in
        try tx.execute("UPDATE notes SET typed_copy = \(first) WHERE id = \(id)")
      }
    }
  }
  let left = try #require(try await store.note(id: first)?.text)

  let second = try await typed("typed on", over: "typed")
  #expect(second != first)
  #expect(try await store.note(id: first)?.text == left, "the typing went on in the person's copy")
  let heading = "Conflicted copy of “typed on”, 2023-11-14 22:13\n\n"
  #expect(try await store.note(id: second)?.text == heading + "typed on")
  try #require(try await store.noteLockedBesideItsPlainTyping(id: id) != nil)
  #expect(try await typed("typed on, and on", over: "typed on") == second)
  #expect(try await store.note(id: second)?.text == heading + "typed on, and on")
  #expect(try await store.storedNote(id: id)?.typedCopy?.id == second)
}

enum WhoWroteTheCopy: CaseIterable {
  case thePersonHere, aSync
}

/// The copy has another heading line by the time the lock sheet's password is typed. What the person made of it is theirs
/// here as where typing goes on, and no press on another note locks it.
@Test(.temporaryFolder, arguments: WhoWroteTheCopy.allCases)
func aLockPressLeavesACopyThatIsNoLongerAsThisDeviceWroteItAndTypingGoesOnInAnother(
  _ who: WhoWroteTheCopy
) async throws {
  let store = try await openStore(at: tempStoreURL("sheet-over-a-renamed-copy"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  try await lockNote(
    store, id, blob: makeLockedNote("secret", password: lockPassword).blob, now: 1_700_000_000_000)
  func typed(_ text: String, over held: String) async throws -> String {
    let answer = try await store.writeEdit(
      id: id, .plain(text), typedOver: .text(held), bringsBack: true, now: 9, timeZone: .gmt)
    return try #require(answer.copy, "the edit over the lock ended \(answer)")
  }
  func press() async throws -> PlainNoteSeal {
    try await store.sealPlainNote(id: id, now: 10) { text in
      try makeLockedNote(text, password: lockPassword).blob
    }
  }
  let theirs = "My own name\n\ntyped"
  let first = try await typed("typed", over: "secret")
  switch who {
  case .thePersonHere: try await editNote(store, first, to: theirs, now: 10)
  case .aSync:
    let pushed = try #require(try await store.storedNote(id: first))
    try #require(try await answer(store, pushed, .accepted(on: v(1))))
    let read = try #require(try await store.storedNote(id: first))
    try await page(
      store, .change(read: read, .take(.text(theirs), on: v(2), editedAt: 10), copy: nil))
  }

  #expect(try await store.noteLockedBesideItsPlainTyping(id: id) == nil)
  #expect(try await press() == .nothingToSeal(locked: try await store.note(id: id)))
  #expect(try await store.note(id: first)?.text == theirs, "the press locked the person's note")

  let second = try await typed("typed on", over: "typed")
  #expect(second != first)
  #expect(try await press().isSealed)
  #expect(try await store.note(id: second)?.isLocked == true)
  #expect(try await store.note(id: first)?.text == theirs)
}

/// The text typed here is in the copy whoever locks the note next, and a text there ends the matter.
@Test(.temporaryFolder) func aSecondLockFromElsewhereLeavesTheRecordOfTheTypedCopyAndATextEndsIt()
  async throws
{
  let (store, pulled) = try await storeWithAPulledRow(at: tempStoreURL("second-lock"))
  func locked(on version: Int, from password: Password) async throws {
    let blob = try makeLockedNote("locked elsewhere", password: password).blob
    let read = try #require(try await store.storedNote(id: pulled.id))
    try await page(
      store,
      .change(read: read, .take(.locked(blob), on: v(version), editedAt: version), copy: nil))
  }
  func typed(_ text: String, over held: String) async throws -> String {
    let answer = try await store.writeEdit(
      id: pulled.id, .plain(text), typedOver: .text(held), bringsBack: true, now: 9, timeZone: .gmt)
    return try #require(answer.copy, "the edit over the lock ended \(answer)")
  }
  try await locked(on: 4, from: lockPassword)
  let copy = try await typed("typed", over: "pulled")

  try await locked(on: 5, from: "another password 12")
  #expect(try await store.storedNote(id: pulled.id)?.typedCopy?.id == copy)
  let sealed = try await store.sealPlainNote(id: pulled.id, now: 10) { text in
    try makeLockedNote(text, password: lockPassword).blob
  }
  #expect(sealed.isSealed)
  #expect(try await store.note(id: copy)?.isLocked == true, "a Lock press did not find the copy")

  let read = try #require(try await store.storedNote(id: pulled.id))
  try await page(
    store, .change(read: read, .take(.text("plain"), on: v(6), editedAt: 6), copy: nil))
  #expect(try await store.storedNote(id: pulled.id)?.typedCopy == nil)
}

/// The copy of the typed text is found by the lock pressed once the delete of the locked note is undone,
/// where a sync brought the same note back before the Undo too.
@Test(.temporaryFolder, arguments: [false, true])
func anUndoneDeleteOfANoteLockedElsewhereKeepsTheRecordOfTheTypedCopy(isBackAlready: Bool)
  async throws
{
  let (store, pulled) = try await storeWithAPulledRow(at: tempStoreURL("undone-delete"))
  let blob = try makeLockedNote("locked elsewhere", password: lockPassword).blob
  let read = try #require(try await store.storedNote(id: pulled.id))
  try await page(
    store, .change(read: read, .take(.locked(blob), on: v(4), editedAt: 4), copy: nil))
  let answer = try await store.writeEdit(
    id: pulled.id, .plain("typed"), typedOver: .text("pulled"), bringsBack: true, now: 9,
    timeZone: .gmt)
  let copy = try #require(answer.copy, "the edit over the lock ended \(answer)")

  let deleted = try #require(try await deleteNote(store, pulled.id, now: 10))
  if isBackAlready {
    let deletedRow = try #require(try await store.storedNote(id: pulled.id))
    try await page(
      store, .change(read: deletedRow, .take(.locked(blob), on: v(5), editedAt: 5), copy: nil))
  }
  #expect(
    try await store.restore(deleted, timeZone: .gmt)
      == (isBackAlready ? .isThereAlready : .broughtBack))
  let sealed = try await store.sealPlainNote(id: pulled.id, now: 11) { text in
    try makeLockedNote(text, password: lockPassword).blob
  }
  #expect(sealed.isSealed)
  #expect(try await store.note(id: copy)?.isLocked == true, "a Lock press did not find the copy")
}

@Test(.temporaryFolder) func anEditOfATombstoneWritesNothingAndSaysSo() async throws {
  let store = try await openStore(at: tempStoreURL("text-on-tombstone"))
  let id = testID()
  try await store.createNote(id: id, text: "kept", now: 1)
  #expect(
    try await answer(store, try #require(try await store.storedNote(id: id)), .accepted(on: v(1))))
  _ = try #require(try await deleteNote(store, id, now: 2))
  let tombstone = try #require(try await store.storedNote(id: id))

  #expect(
    try await store.writeEdit(
      id: id, .plain("typed after the delete"), typedOver: .text("kept"), bringsBack: false, now: 3,
      timeZone: .gmt)
      == .notWritten(.deleted))
  #expect(try await store.storedNote(id: id) == tombstone)
}

@Test(.temporaryFolder) func sealingAPlainNoteSealsTheTextTheRowHolds() async throws {
  let store = try await openStore(at: tempStoreURL("seal"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let plain = try #require(try await store.storedNote(id: id))
  let sealed = Mutex("")
  let landed = try await store.sealPlainNote(id: id, now: 2) { text in
    sealed.withLock { $0 = text }
    return try makeLockedNote(text, password: lockPassword).blob
  }
  #expect(sealed.withLock { $0 } == "secret")
  let note = try #require(try await store.storedNote(id: id))
  #expect(
    landed == .sealed(try #require(note.note), text: "secret", beside: nil),
    "the seal answered another row than the one it left"
  )
  #expect(note.text == nil)
  #expect(note.isLocked)
  #expect(note.isWaiting)
  #expect(note.updatedAt == 2)
  #expect(note.revision > plain.revision)
}

@Test(.temporaryFolder) func sealingAnAlreadyLockedNoteWritesNothing() async throws {
  let store = try await openStore(at: tempStoreURL("double-lock"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 100)
  let blob = try makeLockedNote("secret", password: lockPassword).blob
  try await lockNote(store, id, blob: blob, now: 200)

  let locked = try #require(try await store.storedNote(id: id))
  let another = try makeLockedNote("another", password: lockPassword).blob
  #expect(
    try await store.sealPlainNote(id: id, now: 300) { _ in another }
      == .nothingToSeal(locked: locked.note), "a press does not learn that the note is locked")
  #expect(try await store.storedNote(id: id) == locked)
  #expect(locked.blob == blob)
}

@Test(.temporaryFolder)
func aRewrapAnswersTheLockedNotesItLeftAsTheyWereAndNoPlainOne() async throws {
  let store = try await openStore(at: tempStoreURL("blob-others"))
  let (moved, kept, plain) = (testID(), testID(), testID())
  for id in [moved, kept, plain] {
    try await store.createNote(id: id, text: "secret", now: 1)
  }
  let held = try makeLockedNote("secret", password: lockPassword).blob
  try await lockNote(store, moved, blob: held, now: 2)
  let other = try makeLockedNote("secret", password: "earlier").blob
  try await lockNote(store, kept, blob: other, now: 2)
  let next = try makeLockedNote("secret", password: "another").blob

  let answer = try await store.rewrapLockedBlobsAnsweringTheOthers([
    BlobChange(id: moved, expected: held, blob: next)
  ])
  #expect(answer.rewrapped.map(\.blob) == [next])
  #expect(answer.others == [kept])
  let stale = try await store.rewrapLockedBlobsAnsweringTheOthers([
    BlobChange(id: moved, expected: held, blob: next)
  ])
  #expect(stale.rewrapped == [])
  #expect(Set(stale.others) == [moved, kept])
}

@Test(.temporaryFolder) func aRewrapLandsOnlyAgainstTheBlobTheRowHoldsAndKeepsTheRowsEditDate()
  async throws
{
  let store = try await openStore(at: tempStoreURL("blob-rewrap"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let held = try makeLockedNote("secret", password: lockPassword).blob
  try await lockNote(store, id, blob: held, now: 2)
  let next = try makeLockedNote("secret", password: "another").blob

  #expect(try await store.rewrapLockedBlobs([BlobChange(id: id, expected: next, blob: next)]) == [])
  let moved = try await store.rewrapLockedBlobs([BlobChange(id: id, expected: held, blob: next)])
  let note = try #require(try await store.storedNote(id: id))
  #expect(
    moved == [try #require(note.note)], "the rewrap answered another row than the one it left")
  #expect(note.blob == next)
  #expect(note.isWaiting)
  #expect(note.updatedAt == 2)
}

@Test(.temporaryFolder) func deletingANoteNeverUploadedRemovesTheRow() async throws {
  let store = try await openStore(at: tempStoreURL("delete-fresh"))
  let id = testID()
  try await store.createNote(id: id, text: "gone", now: 1)
  _ = try #require(try await deleteNote(store, id, now: 2))
  #expect(try await store.storedNote(id: id) == nil)
}

@Test(.temporaryFolder) func deletingAnUploadedNoteLeavesAWaitingTombstoneDatedByTheDelete()
  async throws
{
  let store = try await openStore(at: tempStoreURL("delete-uploaded"))
  let id = testID()
  try await store.createNote(id: id, text: "kept", now: 1)
  let uploaded = try #require(try await store.storedNote(id: id))
  #expect(try await answer(store, uploaded, .accepted(on: v(1))))
  _ = try #require(try await deleteNote(store, id, now: 2))
  let tombstone = try #require(try await store.storedNote(id: id))
  #expect(tombstone.isDeleted)
  #expect(tombstone.text == nil)
  #expect(tombstone.blob == nil)
  #expect(tombstone.isWaiting)
  #expect(try tombstone.base == v(1))
  #expect(tombstone.updatedAt == 2)
  #expect(tombstone.revision > uploaded.revision)
}

@Test(.temporaryFolder) func anEmptyNoteIsDiscardedByEitherDeleteShape() async throws {
  let store = try await openStore(at: tempStoreURL("discard"))
  let neverUploaded = testID()
  try await store.createNote(id: neverUploaded, text: "", now: 1)
  #expect(try await store.discardEmptyNote(id: neverUploaded, now: 2))
  #expect(try await store.storedNote(id: neverUploaded) == nil)

  let uploaded = testID()
  try await store.createNote(id: uploaded, text: "", now: 1)
  let empty = try #require(try await store.storedNote(id: uploaded))
  #expect(try await answer(store, empty, .accepted(on: v(1))))
  #expect(try await store.discardEmptyNote(id: uploaded, now: 3))
  let tombstone = try #require(try await store.storedNote(id: uploaded))
  #expect(tombstone.isDeleted)
  #expect(tombstone.isWaiting)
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
  let blob = try makeLockedNote("kept", password: lockPassword).blob
  try await lockNote(store, locked, blob: blob, now: 2)
  #expect(
    try await answer(
      store, try #require(try await store.storedNote(id: tombstone)), .accepted(on: v(1))))
  _ = try #require(try await deleteNote(store, tombstone, now: 3))
  let before = [
    try await store.storedNote(id: withText), try await store.storedNote(id: locked),
    try await store.storedNote(id: tombstone),
  ]

  for id in [withText, locked, tombstone] {
    #expect(try await store.discardEmptyNote(id: id, now: 4) == false, "discarding \(id)")
  }
  #expect(
    [
      try await store.storedNote(id: withText), try await store.storedNote(id: locked),
      try await store.storedNote(id: tombstone),
    ] == before)
}

@Test(.temporaryFolder) func aConflictCopyUnderAnIDWithCapitalsIsRefusedAndNothingLands()
  async throws
{
  let store = try await openStore(at: tempStoreURL("copy-id-capitals"))
  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  let note = try #require(try await store.storedNote(id: id))
  let copyID = "0B79EC50-1111-4FBD-8654-4566A6B1A111"

  await #expect(throws: NoteIDNotLowercase(id: copyID)) {
    _ = try await answer(
      store, note, .keep(on: v(2), as: .edited),
      copy: ConflictCopy(id: copyID, content: .text("theirs"), editedAt: 2, met: v(4)))
  }
  #expect(try await store.storedNote(id: copyID) == nil)
  #expect(try await store.storedNote(id: id) == note)
}

/// What the store holds of a password change over a note that waits in each way.
@Test(
  .temporaryFolder,
  arguments: [
    (Waiting.no, Waiting.rewrapped), (.lost, .rewrapped), (.rewrapped, .rewrapped),
    (.edited, .edited),
  ])
func aRewrapLeavesAnUnsentEditAnEdit(before: Waiting, after: Waiting) async throws {
  let store = try await openStore(at: tempStoreURL("rewrap-waits"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let held = try makeLockedNote("secret", password: lockPassword).blob
  try await lockNote(store, id, blob: held, now: 2)
  let read = try #require(try await store.storedNote(id: id))
  try #require(try await answer(store, read, .keep(on: v(1), as: before)))

  let next = try makeLockedNote("secret", password: "another").blob
  try #require(
    try await store.rewrapLockedBlobs([BlobChange(id: id, expected: held, blob: next)]).count == 1)
  #expect(try await store.storedNote(id: id)?.waiting == after)
}

/// In one transaction, so a note typed into as its turn came is not left behind the ones that are to go up after it.
@Test(.temporaryFolder) func aNoteIsReadToBeSentAsItStandsWithTheHashOfItsBlob() async throws {
  let store = try await openStore(at: tempStoreURL("record-sending"))
  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)
  let standing = try #require(try await store.storedNote(id: id))
  let given = Mutex<StoredNote?>(nil)
  let read = try #require(
    try await store.recordSending(of: id) { note in
      given.withLock { $0 = note }
      return .live(Data([1]))
    })
  #expect(given.withLock { $0 } == standing)
  #expect(read.content == .live(Data([1])))
  #expect(read.hash == SentHash(of: Data([1])))
  #expect(read.note.sent == [SentHash(of: Data([1]))])
  #expect(try await store.storedNote(id: id) == read.note)

  try await editNote(store, id, to: "typed on", now: 2)
  _ = try #require(try await deleteNote(store, id, now: 3))
  let delete = try #require(try await store.recordSending(of: id) { _ in .deleted })
  #expect(delete.hash == nil)
  #expect(try await store.storedNote(id: id) == delete.note)
  #expect(try await store.recordSending(of: testID()) { _ in .deleted } == nil)
}

/// Read ahead of the write, the note would be found changed and left to the next run, and the ones after it would go first.
@Test(.temporaryFolder) func aNoteTypedIntoAsItsTurnComesIsSentInThatTurnWithWhatWasTyped()
  async throws
{
  let store = try await openStore(at: tempStoreURL("typed-as-its-turn-comes"))
  let id = testID()
  try await store.createNote(id: id, text: "before", now: 1)

  let (typing, sending) = try await whileTheWriterIsHeld(of: store) {
    (
      Task.immediate {
        try await store.writeEdit(
          id: id, .plain("typed"), typedOver: .text("before"), bringsBack: false, now: 2,
          timeZone: .gmt)
      },
      Task.immediate {
        try await store.recordSending(of: id) { note in .live(Data((note.text ?? "").utf8)) }
      }
    )
  }
  #expect(try await typing.value.isInPlace)
  let sent = try #require(try await sending.value, "the note was passed over")
  #expect(sent.content == .live(Data("typed".utf8)), "sealed from the note as it was before")
  #expect(sent.note.text == "typed")
}

/// What `ask` asks of the store, each by a `Task.immediate`, which returns once its first call of the store waits its turn:
/// the writes run in the order they were asked for once all of it is asked. A read among them does not wait for the
/// writer, so it finds the store as it was before them.
private func whileTheWriterIsHeld<Asked>(of store: LocalStore, _ ask: () throws -> Asked)
  async throws -> Asked
{
  let other = testID()
  try await store.createNote(id: other, text: "holds the writer", now: 1)
  let lock = try makeLockedNote("holds the writer", password: lockPassword).blob
  let (isHeld, held) = AsyncStream.makeStream(of: Void.self)
  let release = DispatchSemaphore(value: 0)
  let holder = Task {
    try await store.sealPlainNote(id: other, now: 1) { _ in
      held.finish()
      release.wait()
      return lock
    }
  }
  for await _ in isHeld {}
  let asked = Result { try ask() }
  // Reads run in the order they were asked for too, so one of `ask`'s has begun before this one ends
  let read = await Result { try await store.notes() }
  release.signal()
  _ = try await holder.value
  _ = try read.get()
  return try asked.get()
}

@Test(.temporaryFolder) func theNewestOfTheUnansweredPutsAreRememberedAndNoMore() async throws {
  let store = try await openStore(at: tempStoreURL("remember-bound"))
  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)
  let blobs = (0...sentKept).map { Data("\($0)".utf8) }
  for blob in blobs { _ = try await store.recordSending(of: id) { _ in .live(blob) } }
  #expect(
    try await store.storedNote(id: id)?.sent == blobs.dropFirst().map { SentHash(of: $0) })
}

/// Left on the versions from before the delete, the note's next push would meet the delete.
@Test(.temporaryFolder) func anAcceptedDeleteThatWasUndoneMeanwhileMovesTheNoteOntoItsVersions()
  async throws
{
  let store = try await openStore(at: tempStoreURL("undone-during-the-put"))
  let deleted = try await deletedNote(store, text: "typed")
  let read = try #require(try await store.storedNote(id: deleted.id))
  try await store.restore(deleted, timeZone: .gmt)

  #expect(try await answer(store, read, .accepted(on: v(2))) == false)
  let note = try #require(try await store.storedNote(id: deleted.id))
  #expect(note.text == "typed")
  #expect(try note.base == v(2))
  #expect(note.waiting == .edited)
}

private func answer(
  _ store: LocalStore, _ note: StoredNote, _ edit: Edit, copy: ConflictCopy? = nil
)
  async throws -> Bool
{
  try await store.writePushAnswer(.change(read: note, edit, copy: copy))
}

/// A note on version 1, edited at 100 and deleted since.
private func deletedNote(_ store: LocalStore, text: String) async throws -> DeletedNote {
  let id = testID()
  try await store.createNote(id: id, text: text, now: 100)
  try await #require(
    try answer(store, try #require(await store.storedNote(id: id)), .accepted(on: v(1))))
  return try #require(try await deleteNote(store, id, now: 200))
}

@Test(.temporaryFolder)
func restoringADeletedNoteWritesItsTextBackWaitingOnTheVersionAndTimeItHad() async throws {
  let store = try await openStore(at: tempStoreURL("restore-tombstone"))
  let deleted = try await deletedNote(store, text: "kept")
  try await store.restore(deleted, timeZone: .gmt)
  let restored = try #require(try await store.storedNote(id: deleted.id))
  #expect(restored.body == .living(.text("kept")))
  #expect(restored.isWaiting)
  #expect(try restored.base == v(1))
  #expect(restored.updatedAt == 100)
}

@Test(.temporaryFolder) func restoringADeletedNoteWhoseRowThePushRemovedRecreatesItWaiting()
  async throws
{
  let store = try await openStore(at: tempStoreURL("restore-removed"))
  let deleted = try await deletedNote(store, text: "gone")
  let id = deleted.id
  #expect(try await answer(store, try #require(try await store.storedNote(id: id)), .remove))
  #expect(try await store.storedNote(id: id) == nil)

  try await store.restore(deleted, timeZone: .gmt)
  let recreated = try #require(try await store.storedNote(id: id))
  #expect(recreated.body == .living(.text("gone")))
  #expect(recreated.isWaiting)
  #expect(try recreated.base == v(1))
  #expect(recreated.updatedAt == 100)
}

@Test(.temporaryFolder) func aGuardedWriteWithAStaleRevisionWritesNothing() async throws {
  let store = try await openStore(at: tempStoreURL("cas"))
  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  let read = try #require(try await store.storedNote(id: id))
  try await editNote(store, id, to: "v2", now: 2)

  #expect(try await answer(store, read, .accepted(on: v(3))) == false)
  #expect(try await answer(store, read, .keep(on: v(4), as: .edited)) == false)
  #expect(try await answer(store, read, .take(.text("server"), on: v(4), editedAt: 9)) == false)
  #expect(try await answer(store, read, .remove) == false)
  #expect(
    try await answer(
      store, read, .keep(on: v(4), as: .edited),
      copy: ConflictCopy(id: "copy", content: .text("server"), editedAt: 9, met: v(4)))
      == false)
  let after = try #require(try await store.storedNote(id: id))
  #expect(after.text == "v2")
  #expect(try after.base == v(3))
  #expect(after.isWaiting)
  #expect(try await store.storedNote(id: "copy") == nil)

  #expect(try await answer(store, after, .accepted(on: v(4))))
  let caught = try #require(try await store.storedNote(id: id))
  #expect(try caught.base == v(4))
  #expect(!caught.isWaiting)
}

private func uploadedNote(_ store: LocalStore, _ text: String, now: Int = 1) async throws -> String
{
  let id = testID()
  try await store.createNote(id: id, text: text, now: now)
  try await #require(
    try answer(store, try #require(try await store.storedNote(id: id)), .accepted(on: v(1))))
  return id
}

@Test(.temporaryFolder) func aResurrectedNoteStandsOnTheServersVersionLivingWithNothingWaiting()
  async throws
{
  let store = try await openStore(at: tempStoreURL("resurrect"))
  let id = try await uploadedNote(store, "kept")
  _ = try #require(try await deleteNote(store, id, now: 2))
  let tombstone = try #require(try await store.storedNote(id: id))

  #expect(try await answer(store, tombstone, .take(.text("server"), on: v(4), editedAt: 9)))
  let note = try #require(try await store.storedNote(id: id))
  #expect(!note.isDeleted)
  #expect(note.text == "server")
  #expect(try note.base == v(4))
  #expect(!note.isWaiting)
  #expect(note.updatedAt == 9)
  #expect(note.revision > tombstone.revision)
}

@Test(.temporaryFolder)
func aNoteDeletedDuringItsFirstPutLeavesADeleteThatWaitsOnTheAnswer()
  async throws
{
  let store = try await openStore(at: tempStoreURL("first-upload-tombstone"))
  let id = testID()
  try await store.createNote(id: id, text: "gone", now: 1)
  let sent = try #require(try await store.recordSending(of: id) { _ in .live(Data([1])) }).note
  _ = try #require(try await deleteNote(store, id, now: 2))
  let deleted = try #require(
    try await store.storedNote(id: id),
    "the server may hold the note, and nothing tells it of the delete")
  #expect(deleted.isDeleted)
  #expect(deleted.sent == [SentHash(of: Data([1]))])

  #expect(try await answer(store, sent, .accepted(on: v(1))) == false)
  let waiting = try #require(try await store.storedNote(id: id))
  #expect(waiting.isDeleted)
  #expect(waiting.waiting == .edited)
  #expect(try waiting.base == v(1))
  #expect(waiting.sent == [])
}

@Test(.temporaryFolder)
func anAcceptedAnswerStandsARowEditedThenDeletedDuringTheUploadOnTheAppliedVersionStillWaiting()
  async throws
{
  let store = try await openStore(at: tempStoreURL("cas-tombstone"))
  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  #expect(
    try await answer(store, try #require(try await store.storedNote(id: id)), .accepted(on: v(1))))
  try await editNote(store, id, to: "v2", now: 2)
  let read = try #require(try await store.storedNote(id: id))
  let deleted = try #require(try await deleteNote(store, id, now: 3))

  #expect(try await answer(store, read, .accepted(on: v(2))) == false)
  let tombstone = try #require(try await store.storedNote(id: id))
  #expect(tombstone.isDeleted)
  #expect(try tombstone.base == v(2))
  #expect(tombstone.isWaiting)

  try await store.restore(deleted, timeZone: .gmt)
  #expect(try await answer(store, read, .accepted(on: v(3))) == false)
  let restored = try #require(try await store.storedNote(id: id))
  #expect(restored.text == "v2")
  #expect(try restored.base == v(3))
  #expect(restored.isWaiting)

  #expect(try await answer(store, read, .accepted(on: v(9))) == false)
  #expect(try await store.storedNote(id: id)?.base == v(3))
}

@Test(.temporaryFolder) func anOwnSavesVersionsAreTakenOverAnEditMadeSinceTheRead() async throws {
  let store = try await openStore(at: tempStoreURL("own-save"))
  let id = testID()
  try await store.createNote(id: id, text: "sent", now: 1)
  let sent = try #require(try await store.recordSending(of: id) { _ in .live(Data([1])) }).note
  try await editNote(store, id, to: "typed on", now: 2)

  #expect(try await answer(store, sent, .ownSave(on: v(1))))
  let note = try #require(try await store.storedNote(id: id))
  #expect(note.text == "typed on")
  #expect(try note.base == v(1))
  #expect(note.waiting == .edited)
  #expect(note.sent == [])
}

/// A base is found by its versions: their order in the file is the encoder's, of whichever system wrote the row.
@Test(.temporaryFolder) func aBaseWrittenInAnotherOrderIsTheSameBase() async throws {
  let path = try tempStoreURL("another-order")
  let store = try await openStore(at: path)
  let id = testID()
  try await store.createNote(id: id, text: "sent", now: 1)
  for edit in [Edit.accepted(on: try v(1)), .ownSave(on: try v(1))] {
    try await withFile(path, file: .mustExist) { db in
      try await db.write { tx in
        try tx.execute(#"UPDATE notes SET base = '{"e2":1,"e10":2}'"#)
      }
    }
    let read = try #require(try await store.storedNote(id: id))
    try #require(try read.base == saved(["e2": 1, "e10": 2]))
    try await editNote(store, id, to: "typed on, \(edit)", now: 2)

    _ = try await answer(store, read, edit)
    #expect(try await store.storedNote(id: id)?.base == v(1), "\(edit)")
  }
}

/// How a put ended, and whether the hash of its blob is then still among what the server may hold; the hash of an
/// earlier put that got no answer is there before each.
@Test(
  .temporaryFolder,
  arguments: [
    (PutEnd.accepted, []), (.refused(.tooLarge), [PutBlob.earlier]),
    (.refused(.badRequest), [.earlier]), (.metAnotherText, []),
    (.metAnotherTextWhileTypedInto, [.earlier, .this]),
    (.refused(.network), [.earlier, .this]), (.refused(.serverError(500)), [.earlier, .this]),
    (.refused(.otherForm), [.earlier, .this]),
  ])
func whatTheServerMayHoldIsForgottenAsItAnswers(end: PutEnd, left: [PutBlob]) async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  let earlier = SentHash(of: Data([1]))
  _ = try await store.recordSending(of: id) { _ in .live(Data([1])) }
  switch end {
  case .accepted:
    break
  case .refused(let error):
    await fake.setPutError(id: id, error: error)
  case .metAnotherText, .metAnotherTextWhileTypedInto:
    await fake.placeRow(
      id: id, versions: try v(4), saveNumber: 4, blob: try sealed("from elsewhere", id: id))
    if case .metAnotherTextWhileTypedInto = end {
      await fake.setEditDuringPut { _ in
        try? await editNote(store, id, to: "typed during the upload", now: 2)
      }
    }
  }

  // A page would meet the note again
  await fake.setPullsDown(true)
  _ = await sync.run(after: Refusals())

  let note = try #require(try await store.storedNote(id: id))
  #expect(note.sent.contains(earlier) == left.contains(.earlier))
  #expect(note.sent.filter { $0 != earlier }.count == (left.contains(.this) ? 1 : 0))
}

enum PutEnd {
  case accepted, metAnotherText, metAnotherTextWhileTypedInto
  case refused(NotesAPIError)
}

enum PutBlob {
  case earlier, this
}

extension LocalStore {
  /// A page whose writes were decided before.
  @discardableResult
  func writePullPage(writes: [NoteWrite], resume: Int, epoch: String, walk: WalkPage?)
    async throws -> (point: PullPoint, writes: [NoteWrite], swept: Int)
  {
    try await writePullPage(naming: [], resume: resume, epoch: epoch, walk: walk) { _ in writes }
  }
}

private func page(_ store: LocalStore, _ writes: NoteWrite..., resume: Int = 1) async throws {
  try await store.writePullPage(writes: writes, resume: resume, epoch: "epoch", walk: nil)
}

@Test(.temporaryFolder) func everyWriteOfAContentTakesARevisionOfItsOwnAndNoOtherWriteMovesIt()
  async throws
{
  let store = try await openStore(at: tempStoreURL("revisions"))
  let id = testID()
  try await store.createNote(id: id, text: "v1", now: 1)
  let created = try #require(try await store.storedNote(id: id))
  try await editNote(store, id, to: "v2", now: 2)
  let edited = try #require(try await store.storedNote(id: id))
  #expect(edited.revision != created.revision, "a text write")

  try await page(
    store,
    .change(read: edited, .take(.text("server"), on: v(5), editedAt: 3), copy: nil))
  let pulled = try #require(try await store.storedNote(id: id))
  #expect(try await answer(store, pulled, .accepted(on: v(5))))
  #expect(try await store.storedNote(id: id)?.revision == pulled.revision, "an accepted upload")
  try await page(
    store, .change(read: pulled, .keep(on: v(6), as: .edited), copy: nil), resume: 2)
  #expect(
    try await store.storedNote(id: id)?.revision == pulled.revision,
    "the note was put on both versions")

  var taken = [
    ("a create", created.revision), ("a text write", edited.revision),
    ("a pulled content", pulled.revision),
  ]
  let (insertedID, copyID) = (testID(), testID())
  try await page(
    store, .insert(id: insertedID, .text("came"), base: try v(7), editedAt: 3), resume: 3)
  let inserted = try #require(try await store.storedNote(id: insertedID))
  taken.append(("a pulled note", inserted.revision))
  let copied = ConflictCopy(id: copyID, content: .text("copied"), editedAt: 3, met: try v(8))
  try await page(
    store, .change(read: inserted, .keep(on: v(8), as: .edited), copy: copied), resume: 4)
  taken.append(
    ("a sync's conflict copy", try #require(try await store.storedNote(id: copyID)).revision))
  let (blob, key) = try makeLockedNote("sealed", password: lockPassword)
  try await lockNote(store, id, blob: blob, now: 4)
  let locked = try #require(try await store.storedNote(id: id))
  taken.append(("a seal", locked.revision))
  try await editLockedNote(
    store, id, to: "typed on", openedAs: OpenLock(blob: blob, key: key), now: 5)
  taken.append(("a new blob", try #require(try await store.storedNote(id: id)).revision))
  let deleted = try #require(try await deleteNote(store, id, now: 6))
  taken.append(("a delete", try #require(try await store.storedNote(id: id)).revision))
  try await store.restore(deleted, timeZone: .gmt)
  taken.append(("a restore", try #require(try await store.storedNote(id: id)).revision))
  #expect(
    Set(taken.map(\.1)).count == taken.count, "each write took a revision of its own: \(taken)")
}

@Test(.temporaryFolder) func aRevisionIsNeverTakenAgainAfterItsRowIsRemoved() async throws {
  let path = try tempStoreURL("revision-counter")
  let store = try await openStore(at: path)
  let id = testID()
  try await store.createNote(id: id, text: "typed", now: 1)
  try await editNote(store, id, to: "typed again", now: 2)
  let edited = try #require(try await store.storedNote(id: id))
  let deleted = try #require(try await deleteNote(store, id, now: 3))
  #expect(try await store.storedNote(id: id) == nil)

  try await store.restore(deleted, timeZone: .gmt)
  let restored = try #require(try await store.storedNote(id: id))
  #expect(restored.revision > edited.revision)
  _ = try #require(try await deleteNote(store, id, now: 4))
  let other = testID()
  try await openStore(at: path).createNote(id: other, text: "after a relaunch", now: 5)
  #expect(try #require(try await store.storedNote(id: other)).revision > restored.revision)
}

/// A page is decided in the transaction that writes it, so only a mistake of what decides it makes such a write. The answer
/// of a put may meet a note that was typed into since, and is no error.
@Test(.temporaryFolder)
func aPagesWriteThatDoesNotFindItsNoteIsAnErrorThatNamesItAndNothingOfThePageLands()
  async throws
{
  let store = try await openStore(at: tempStoreURL("page-write-lost"))
  let id = try await uploadedNote(store, "v1")
  let read = try #require(try await store.storedNote(id: id))
  try await editNote(store, id, to: "typed since the read", now: 2)
  let edited = try #require(try await store.storedNote(id: id))
  let other = testID()

  for edit in [
    Edit.keep(on: try v(1), as: .edited), .remove,
    .take(.text("server"), on: try v(4), editedAt: 3),
  ] {
    let stale = NoteWrite.change(read: read, edit, copy: nil)
    let refusal = try await #require(throws: LocalStoreError.self, "\(edit)") {
      try await page(store, .insert(id: other, .text("server"), base: v(1), editedAt: 2), stale)
    }
    #expect(refusal == .pageWriteFoundNoNote(id: id))
    #expect(refusal.lineInTheLog.text.contains("note \(id) "))
    #expect(try await store.pullPoint() == nil, "\(edit)")
    #expect(try await store.notes().map(\.id) == [id], "\(edit)")
    #expect(try await store.writePushAnswer(stale) == false, "\(edit)")
    #expect(try await store.storedNote(id: id) == edited, "\(edit)")
  }

  try await page(store, .change(read: edited, .keep(on: v(1), as: .edited), copy: nil))
  #expect(try await store.storedNote(id: id)?.base == v(1))
  try await page(store, .change(read: edited, .remove, copy: nil), resume: 2)
  #expect(try await store.storedNote(id: id) == nil)
}

@Test(.temporaryFolder)
func aPulledNoteTheStoreLacksIsInsertedOnTheRowsVersionAndEditTimeWithNothingWaiting()
  async throws
{
  let store = try await openStore(at: tempStoreURL("pulled-insert"))
  let id = testID()

  try await page(
    store,
    .insert(id: id, .text("server"), base: v(3), editedAt: 5))
  let note = try #require(try await store.storedNote(id: id))
  #expect(note.text == "server")
  #expect(try note.base == v(3))
  #expect(note.updatedAt == 5)
  #expect(note.isWaiting == false)
}

@Test(.temporaryFolder) func aPulledLockedRowKeepsTheServersBlob() async throws {
  let store = try await openStore(at: tempStoreURL("pulled-locked"))
  let fresh = testID()
  let known = try #require(try await store.storedNote(id: try uploadedNote(store, "known")))
  let held = try makeLockedNote("secret", password: lockPassword).blob

  try await page(
    store,
    .insert(id: fresh, .locked(held), base: v(3), editedAt: 5))
  #expect(try await store.storedNote(id: fresh)?.blob == held)
  try await page(
    store,
    .change(read: known, .take(.locked(held), on: v(3), editedAt: 5), copy: nil),
    resume: 2)
  #expect(try await store.storedNote(id: known.id)?.blob == held)
}

@Test(.temporaryFolder) func aPulledPlainRowUnlocksALockedNoteWithNothingWaiting() async throws {
  let store = try await openStore(at: tempStoreURL("pulled-unlock"))
  let id = testID()
  try await store.createNote(id: id, text: "secret", now: 1)
  let blob = try makeLockedNote("secret", password: lockPassword).blob
  try await lockNote(store, id, blob: blob, now: 2)
  #expect(
    try await answer(store, try #require(try await store.storedNote(id: id)), .accepted(on: v(2))))
  let locked = try #require(try await store.storedNote(id: id))

  try await page(
    store,
    .change(read: locked, .take(.text("unlocked elsewhere"), on: v(3), editedAt: 5), copy: nil))
  let note = try #require(try await store.storedNote(id: id))
  #expect(note.isLocked == false)
  #expect(note.text == "unlocked elsewhere")
  #expect(note.blob == nil)
  #expect(try note.base == v(3))
  #expect(note.updatedAt == 5)
  #expect(note.isWaiting == false)
}

@Test(.temporaryFolder) func aPageIsOneTransactionARowWriteFailsAndNothingOfItLands() async throws {
  let store = try await openStore(at: tempStoreURL("page-transaction"))
  let other = testID()
  let refused = "0B79EC50-1111-4FBD-8654-4566A6B1A111"

  await #expect(throws: NoteIDNotLowercase(id: refused)) {
    try await store.writePullPage(
      writes: [
        .insert(id: other, .text("server"), base: v(1), editedAt: 2),
        .insert(id: refused, .text("server"), base: v(1), editedAt: 2),
      ],
      resume: 9, epoch: "e1", walk: WalkPage(ids: [other], isFirst: true, isLast: false))
  }
  #expect(try await store.storedNote(id: other) == nil)
  #expect(try await store.pullPoint() == nil)

  try await store.writePullPage(writes: [], resume: 1, epoch: "e1", walk: nil)
  #expect(try await store.pullPoint() == PullPoint(resume: 1, epoch: "e1", isWalking: false))
}

/// In the transaction that writes it: a note the app puts there while the page is on its way is among them.
@Test(.temporaryFolder) func aPageIsDecidedOnTheNotesItNamesAsTheyStandAsItIsWritten() async throws
{
  let store = try await openStore(at: tempStoreURL("page-rows"))
  let plain = testID()
  let edited = testID()
  let unnamed = testID()
  try await store.createNote(id: plain, text: "plain", now: 1)
  try await store.createNote(id: edited, text: "edited", now: 2)
  try await editNote(store, edited, to: "v2", now: 3)
  try await store.createNote(id: unnamed, text: "not on the page", now: 4)

  let since = testID()
  let given = Mutex<[String: StoredNote]>([:])
  let (creating, writing) = try await whileTheWriterIsHeld(of: store) {
    (
      Task.immediate { try await store.createNote(id: since, text: "put there since", now: 5) },
      Task.immediate {
        _ = try await store.writePullPage(
          naming: [plain, edited, "missing", plain, since], resume: 1, epoch: "e1", walk: nil
        ) { local in
          given.withLock { $0 = local }
          return []
        }
      }
    )
  }
  try await creating.value
  try await writing.value
  let found = given.withLock { $0 }
  #expect(Set(found.keys) == [plain, edited, since])
  #expect(found[plain] == (try await store.storedNote(id: plain)))
  #expect(found[edited] == (try await store.storedNote(id: edited)))
}

@Test(.temporaryFolder)
func theSweepMarksExactlyTheUploadedNotesWithNothingWaitingThatTheWalkNeverReturned()
  async throws
{
  let store = try await openStore(at: tempStoreURL("sweep"))
  let lost = try await uploadedNote(store, "lost")
  let returned = try await uploadedNote(store, "returned")
  let stillWaiting = try await uploadedNote(store, "edited offline")
  try await editNote(store, stillWaiting, to: "typed", now: 2)
  let tombstone = try await uploadedNote(store, "deleted offline")
  _ = try #require(try await deleteNote(store, tombstone, now: 2))
  let neverUploaded = testID()
  try await store.createNote(id: neverUploaded, text: "new", now: 3)

  try await store.writePullPage(
    writes: [], resume: 4, epoch: "epoch2",
    walk: WalkPage(ids: [returned], isFirst: false, isLast: true))

  let lostNote = try #require(try await store.storedNote(id: lost))
  #expect(try lostNote.base == v(1))
  #expect(lostNote.waiting == .lost)
  #expect(lostNote.text == "lost")
  #expect(try await store.storedNote(id: returned)?.isWaiting == false)
  let waitingNote = try #require(try await store.storedNote(id: stillWaiting))
  #expect(try waitingNote.base == v(1))
  #expect(waitingNote.text == "typed")
  let deletedNote = try #require(try await store.storedNote(id: tombstone))
  #expect(deletedNote.isDeleted)
  #expect(try deletedNote.base == v(1))
  #expect(try await store.storedNote(id: neverUploaded)?.base == v(0))
  #expect(try await store.pullPoint() == PullPoint(resume: 4, epoch: "epoch2", isWalking: false))
}

@Test(.temporaryFolder) func aOnePageWalkAfterAnInterruptedOneSweepsAgainstItsOwnIds() async throws
{
  let store = try await openStore(at: tempStoreURL("walk-restart"))
  let lost = try await uploadedNote(store, "lost")

  try await store.writePullPage(
    writes: [], resume: 1, epoch: "e1",
    walk: WalkPage(ids: [lost], isFirst: true, isLast: false))
  #expect(try await store.pullPoint() == PullPoint(resume: 1, epoch: "e1", isWalking: true))

  try await store.writePullPage(
    writes: [], resume: 1, epoch: "epoch2", walk: WalkPage(ids: [], isFirst: true, isLast: true))
  let note = try #require(try await store.storedNote(id: lost))
  #expect(try note.base == v(1))
  #expect(note.waiting == .lost)
  #expect(try await store.pullPoint() == PullPoint(resume: 1, epoch: "epoch2", isWalking: false))
}

@Test(.temporaryFolder) func aOnePageWalkKeepsTheNotesItsPageReturned() async throws {
  let store = try await openStore(at: tempStoreURL("walk-one-page"))
  let returned = try await uploadedNote(store, "returned")

  try await store.writePullPage(
    writes: [], resume: 1, epoch: "epoch2",
    walk: WalkPage(ids: [returned], isFirst: true, isLast: true))
  let note = try #require(try await store.storedNote(id: returned))
  #expect(try note.base == v(1))
  #expect(note.isWaiting == false)
}

@Test(.temporaryFolder) func aPagesIdsAreRememberedUntilTheWalkEnds() async throws {
  let store = try await openStore(at: tempStoreURL("walk-ids"))
  let returned = try await uploadedNote(store, "returned")

  try await store.writePullPage(
    writes: [], resume: 1, epoch: "epoch2", walk: WalkPage(ids: [], isFirst: true, isLast: false))
  try await store.writePullPage(
    writes: [], resume: 2, epoch: "epoch2",
    walk: WalkPage(ids: [returned], isFirst: false, isLast: false))
  try await store.writePullPage(
    writes: [], resume: 3, epoch: "epoch2", walk: WalkPage(ids: [], isFirst: false, isLast: true))
  let note = try #require(try await store.storedNote(id: returned))
  #expect(try note.base == v(1))
  #expect(note.isWaiting == false)
}

@Test(.temporaryFolder) func aNewWalkForgetsTheIdsOfTheWalkItReplaces() async throws {
  let store = try await openStore(at: tempStoreURL("walk-new"))
  let lost = try await uploadedNote(store, "lost")

  try await store.writePullPage(
    writes: [], resume: 1, epoch: "epoch2",
    walk: WalkPage(ids: [lost], isFirst: true, isLast: false))
  try await store.writePullPage(
    writes: [], resume: 1, epoch: "epoch3", walk: WalkPage(ids: [], isFirst: true, isLast: true))
  let note = try #require(try await store.storedNote(id: lost))
  #expect(try note.base == v(1))
  #expect(note.waiting == .lost)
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
    await closeAndSeeItClosed(db)
    return value
  } catch {
    await closeAndSeeItClosed(db)
    throw error
  }
}

/// A store's file made of `script`'s statements, each ending in a semicolon.
private func writeStoreFile(name: String, script: String) async throws -> URL {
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

@Test(.temporaryFolder) func aFreshFileIsStampedWithTheFormsNumber() async throws {
  let path = try tempStoreURL("fresh")
  _ = try await openStore(at: path)
  #expect(try await fileUserVersion(path) == 2)
}

/// Two openings have a writer each. Both have looked at the empty file, where a look is all they take of it, before either
/// makes a table: the file's write lock is held until each has asked for its write.
@Test(.temporaryFolder) func twoOpeningsOfOneNewFileMakeItsTablesOnce() async throws {
  let path = try tempStoreURL("opened-twice")
  let folder = try TemporaryFolder.ofThisTest()
  let holding = try SQLiteDatabase(path: path.path, file: .madeIfMissing)
  let (isHeld, held) = AsyncStream.makeStream(of: Void.self)
  let release = DispatchSemaphore(value: 0)
  let holder = Task {
    try await holding.write { _ in
      held.finish()
      release.wait()
    }
  }
  for await _ in isHeld {}
  var openings: [(database: SQLiteDatabase, task: Task<Void, any Error>)] = []
  for _ in 1...2 {
    let database = try SQLiteDatabase(path: path.path, file: .mustExist)
    folder.atTheTestsEnd { await closeAndSeeItClosed(database) }
    openings.append(
      (database, Task.immediate { try await LocalStore.prepare(database, at: path) }))
  }
  folder.atTheTestsEnd { await closeAndSeeItClosed(holding) }
  // Reads of one database run in the order they were asked for, so a read of an opening's has ended before this one
  var reads: [Result<Int?, any Error>] = []
  for (database, _) in openings {
    reads.append(
      await Result { try await database.read { tx in try tx.value("SELECT 1") as Int? } })
  }
  release.signal()
  try await holder.value
  for read in reads { _ = try read.get() }
  for (_, task) in openings { try await task.value }
  #expect(try await fileUserVersion(path) == 2)
  #expect(try await openStore(at: path).notes() == [])
}

@Test(.temporaryFolder) func theSchemaRefusesARowOfTwoContentsOrOfNoneAndAnUnknownWait()
  async throws
{
  let path = try tempStoreURL("check")
  _ = try await openStore(at: path)
  let columns =
    "INSERT INTO notes (id, text, blob, edited_at, base, deleted, waiting, sent, revision) VALUES "
  try await withFile(path, file: .mustExist) { db in
    try await db.write { tx in
      try tx.execute(SQL(trusted: columns + "('ok', 'text', NULL, 1, '{}', 0, 'no', '[]', 1)"))
    }
    let refused = [
      "('x', 'text', X'02', 1, '{}', 0, 'no', '[]', 1)",
      "('y', NULL, NULL, 1, '{}', 0, 'no', '[]', 1)",
      "('z', 'text', NULL, 1, '{}', 1, 'no', '[]', 1)",
      "('w', 'text', NULL, 1, '{}', 0, 'later', '[]', 1)",
    ]
    for row in refused {
      await #expect(throws: SQLiteError.self, "accepted: \(columns)\(row)") {
        try await db.write { tx in try tx.execute(SQL(trusted: columns + row)) }
      }
    }
  }
}

/// The form of the app before this one, a file with rows and no number, and a later build's.
@Test(.temporaryFolder, arguments: [0, 1, 3])
func aFileOfAnotherFormIsRefusedByItsNumberAndNotChanged(form: Int) async throws {
  let url = try await writeStoreFile(
    name: "form-\(form)",
    script: """
      PRAGMA user_version = \(form);
      CREATE TABLE notes (
        id           TEXT PRIMARY KEY,
        text         TEXT,
        blob         BLOB,
        edited_at    INTEGER NOT NULL,
        base_version INTEGER NOT NULL,
        deleted      INTEGER NOT NULL,
        dirty        INTEGER NOT NULL,
        revision     INTEGER NOT NULL
      );
      INSERT INTO notes VALUES ('a', 'typed in the app before', NULL, 1, 3, 0, 1, 1);
      """)
  let before = try Data(contentsOf: url)

  let refusal = try await #require(throws: LocalStoreError.self) {
    _ = try await openStore(at: url)
  }
  // First: a database nobody closed closes itself some milliseconds after its last reference goes
  #expect(
    !FileManager.default.fileExists(atPath: url.path + "-wal"), "the refused file was left open")
  #expect(
    refusal.lineInTheLog.text.contains("\(url.path) is of form \(form)"),
    "the open threw \(refusal)")
  #expect(try Data(contentsOf: url) == before)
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
  await closeAndSeeItClosed(store)
  #expect(
    !FileManager.default.fileExists(atPath: wal.path), "the closed store left its -wal file behind")
  #expect(try await openStore(at: url).notes().map(\.text) == ["kept"])
}

/// The next number taken from anything else could be one a sync's guard has read.
@Test(.temporaryFolder) func aFileThatLostItsRevisionCounterTakesNoEdit() async throws {
  let path = try tempStoreURL("revision-lost")
  let id = testID()
  let store = try await openStore(at: path)
  try await store.createNote(id: id, text: "v1", now: 1)
  try await withFile(path, file: .mustExist) { db in
    try await db.write { tx in
      try tx.execute(SQL(trusted: "DELETE FROM sync_state WHERE key = 'revision'"))
    }
  }

  await #expect(throws: LocalStoreError.noRevisionCounter) {
    try await editNote(store, id, to: "typed", now: 2)
  }
  #expect(try await store.storedNote(id: id)?.text == "v1")
}

/// Which note or point it was cannot be asked of the server afterwards.
@Test(.temporaryFolder) func anAnswerTheContractRulesOutIsInTheRunsLineWithWhatShowsIt()
  async throws
{
  let id = testID()
  let row = NoteRow(id: id, versions: try v(1), content: .deleted, updatedAt: 5)
  let pages = [
    ("a page that names note \(id) twice", [row, row], 1, false),
    ("a page of 0 rows asked from 0 that ends at -1, without more to come", [], -1, false),
    ("a page of 0 rows asked from 0 that ends at 0, with more to come", [], 0, true),
  ]
  for (index, (line, notes, next, hasMore)) in pages.enumerated() {
    let page = ChangesResponse(epoch: "e1", notes: notes, next: next, hasMore: hasMore)
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let sync = Sync(
      store: try await openStore(at: tempStoreURL("ruled-out-\(index)")),
      api: AnswersAsGiven(server: fake, page: page), locale: english,
      calendar: Calendar(identifier: .gregorian), now: { testNow }, masterKey: { key })
    let run = await sync.run(after: Refusals())
    #expect(run.end == .serverProblem)
    #expect(run.lines.last?.text.hasPrefix("sync ended serverProblem on \(line) after ") == true)
  }
}

/// The server takes a put whose base covers its row. Met as another device's save, the row would leave one more copy of
/// its text at each sync.
@Test(.temporaryFolder) func aRefusedPutWhoseBaseCoversTheRowIsInTheRunsLineAndWritesNoCopy()
  async throws
{
  let (store, honest, fake) = try await makeUnlockedClient()
  let id = testID()
  try await store.createNote(id: id, text: "mine", now: 1)
  try #require(await honest.syncNow() == .idle)
  try await editNote(store, id, to: "mine, typed on", now: 2)
  let row = NoteRow(
    id: id, versions: try v(1), content: .live(try sealed("from elsewhere", id: id)), updatedAt: 5)
  let sync = Sync(
    store: store, api: AnswersAsGiven(server: fake, refusal: row), locale: english,
    calendar: Calendar(identifier: .gregorian), now: { testNow }, masterKey: { key })

  let run = await sync.run(after: Refusals())
  #expect(run.end == .serverProblem)
  let line =
    "a row on versions \(try v(1).json) that met note \(id), which waits on base \(try v(1).json): that base covers the row, and a row that meets a waiting note is to be one its base does not cover, as the server takes a put on a base that does; look at the server's answer to the put of this note (409), or, where none was refused, at what decided a page's row for a waiting note (SyncDecisions.pullWrites)"
  #expect(run.lines.last?.text.hasPrefix("sync ended serverProblem on \(line) after ") == true)
  #expect(run.copies == [])
  #expect(try await store.notes().map(\.text) == ["mine, typed on"])
  let note = try #require(try await store.storedNote(id: id))
  #expect(note.waiting == .edited)
  #expect(try note.base == v(1))

  #expect(await honest.syncNow() == .idle)
  #expect(try await store.storedNote(id: id)?.waiting == .no)
}

/// The server, but for the page or the refusal it is given to answer with.
private struct AnswersAsGiven: NotesAPI {
  let server: FakeNotesAPI
  var page: ChangesResponse?
  var refusal: NoteRow?

  func changes(since: Int) async throws -> ChangesResponse {
    if let page { return page }
    return try await server.changes(since: since)
  }

  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    if let refusal { return .conflict(current: refusal) }
    return try await server.putNote(
      id: id, base: base, sameAsBase: sameAsBase, content: content, epoch: epoch)
  }

  func keyring() async throws -> KeyringRead { try await server.keyring() }

  func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
    -> PutKeyringOutcome
  {
    try await server.putKeyring(baseVersion: baseVersion, blob: blob, epoch: epoch)
  }
}

@Test(.temporaryFolder) func aConflictCopyThatAPullMadeIsInTheRunsRecord() async throws {
  let (store, sync, fake) = try await makeUnlockedClient()
  let id = testID()
  try await store.createNote(id: id, text: "here", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.placeRow(
    id: id, versions: try saved(["e7": 1]), saveNumber: 1,
    blob: try sealed("from elsewhere", id: id))

  let run = await sync.run(after: Refusals())
  let copy = try #require(try await store.notes().first { $0.id != id })
  #expect(try run.copies == [WrittenCopy(noteID: id, met: saved(["e7": 1]), copyID: copy.id)])
}

@Test(.temporaryFolder) func aPushAnswerAnAppEditBeatIsNeitherCountedNorRecordedAsACopy()
  async throws
{
  let (store, sync, fake) = try await makeUnlockedClient()
  let id = testID()
  try await store.createNote(id: id, text: "first", now: 1)
  #expect(await sync.syncNow() == .idle)
  await fake.saveElsewhere(
    id: id, blob: try sealed("from elsewhere", id: id))
  try await editNote(store, id, to: "mine", now: 2)
  await fake.setEditDuringPut { put in
    guard put == id, await (try? store.storedNote(id: id))??.text == "mine" else { return }
    try? await editNote(store, id, to: "typed during the upload", now: 3)
  }

  let beaten = await sync.run(after: Refusals())
  #expect(beaten.pushed == 0)
  #expect(beaten.copies == [])

  let landed = await sync.run(after: Refusals())
  let copy = try #require(try await store.notes().first { $0.id != id })
  #expect(landed.pushed == 1)
  #expect(try landed.copies == [WrittenCopy(noteID: id, met: v(2), copyID: copy.id)])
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
