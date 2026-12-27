import CryptoKit
import Foundation
import NotesSyncTestSupport
import OSLog
import OneSQLite
import Testing

@testable import NotesCrypto
@testable import NotesSync

private let words = "words nobody is to read, "
/// Fills pages of its own: SQLite removes such a text by giving its pages back, where a short one is cut out of its row.
private let longText = String(repeating: words, count: longTextWords)
private let longTextWords = 1_000

private func lockedBlob(_ text: String) throws -> LockedNote {
  try makeLockedNote(text, password: "lock password 12").blob
}

private func makeSync(_ store: LocalStore, _ server: FakeNotesAPI, key: SymmetricKey) -> Sync {
  Sync(
    store: store, api: server, locale: Locale(identifier: "en_US"),
    calendar: Calendar(identifier: .gregorian), now: { testNow }, masterKey: { key })
}

/// A sync that ends as it begins, for want of the server.
private func syncOffline(_ store: LocalStore) async {
  let server = FakeNotesAPI()
  await server.setNetworkDown(true)
  await makeSync(store, server, key: NotesCrypto.makeMasterKey()).syncNow()
}

@Test(.temporaryFolder, arguments: [1, longTextWords])
func aSealedNotesTextIsInNoFileOnceItIsCleared(timesTheWords: Int) async throws {
  let url = try tempStoreURL("sealed")
  let store = try await openStore(at: url)
  let id = testID()
  let text = String(repeating: words, count: timesTheWords)
  try await store.createNote(id: id, text: text, now: 1)
  try await lockNote(store, id, blob: lockedBlob(text), now: 2)
  try #require(try storeFiles(at: url, holding: words) != [], "nothing was left to clear")

  await store.clearRemovedTexts()

  let holding = try storeFiles(at: url, holding: words)
  #expect(holding == [])
}

@Test(.temporaryFolder)
func aSyncThatPullsAnotherDevicesLockTakesTheNotesTextOutOfTheStoresFiles() async throws {
  let key = NotesCrypto.makeMasterKey()
  let server = FakeNotesAPI()
  await server.setKeyring(try makeKeyringData(key: key))
  let url = try tempStoreURL("pulled-lock")
  let store = try await openStore(at: url)
  let sync = makeSync(store, server, key: key)
  let id = testID()
  try await store.createNote(id: id, text: longText, now: 1)
  #expect(await sync.syncNow() == .idle)
  try #require(try storeFiles(at: url, holding: words) != [], "no file held the text before")

  try await server.saveElsewhere(id: id, lock: try lockedBlob(longText), key: key)
  #expect(await sync.syncNow() == .idle)

  #expect(try await store.note(id: id)?.isLocked == true)
  let holding = try storeFiles(at: url, holding: words)
  #expect(holding == [])
}

@Test(.temporaryFolder)
func aSyncTakesADeletedNotesTextOutOfTheStoresFilesOfflineToo() async throws {
  let url = try tempStoreURL("deleted")
  let store = try await openStore(at: url)
  let id = testID()
  try await store.createNote(id: id, text: longText, now: 1)
  _ = try #require(try await deleteNote(store, id, now: 2))
  try #require(try storeFiles(at: url, holding: words) != [], "nothing was left to clear")

  await syncOffline(store)

  let holding = try storeFiles(at: url, holding: words)
  #expect(holding == [])
}

@Test(.temporaryFolder)
func anOpenTakesOutTheTextThatAProgramEndedRightAfterALockLeftInTheLog() async throws {
  let running = try tempStoreURL("running")
  let store = try await openStore(at: running)
  let id = testID()
  try await store.createNote(id: id, text: longText, now: 1)
  let blob = try lockedBlob(longText)
  try await lockNote(store, id, blob: blob, now: 2)
  // What such a program leaves is the files as they stand while it runs
  let left = try tempStoreURL("left")
  for suffix in ["", "-wal"] {
    try FileManager.default.copyItem(atPath: running.path + suffix, toPath: left.path + suffix)
  }
  try #require(try storeFiles(at: left, holding: words) != [], "nothing was left to clear")

  let reopened = try await openStore(at: left)

  #expect(try await reopened.note(id: id)?.blob == blob)
  let holding = try storeFiles(at: left, holding: words)
  #expect(holding == [])
}

enum EndOfATypedCopy: CaseIterable {
  case aLockPressOnItsNote, itsDelete
}

/// The row of the note that another device locked names the copy of what was typed into it here. A digest of that text would
/// tell whether one that somebody guesses is the one.
@Test(.temporaryFolder, arguments: EndOfATypedCopy.allCases)
func aCopyLockedOrDeletedLeavesNoDigestOfItsTextInTheStoresFiles(_ end: EndOfATypedCopy)
  async throws
{
  let url = try tempStoreURL("typed-copy")
  let store = try await openStore(at: url)
  let id = testID()
  try await store.createNote(id: id, text: "before", now: 1)
  try await lockNote(store, id, blob: lockedBlob("elsewhere"), now: 2)
  let answer = try await store.writeEdit(
    id: id, .plain(words), typedOver: .text("before"), bringsBack: true, now: 3, timeZone: .gmt)
  let copy = try #require(answer.copy, "the edit over the lock ended \(answer)")
  let text = try #require(try await store.note(id: copy)?.text)
  let digests = [text, words].map { Data(SHA256.hash(data: Data($0.utf8))) }

  switch end {
  case .aLockPressOnItsNote: try await lockNote(store, id, blob: lockedBlob(text), now: 4)
  case .itsDelete: _ = try #require(try await deleteNote(store, copy, now: 4))
  }
  try #require(try await store.note(id: copy)?.text == nil, "the copy stands plain")
  await store.clearRemovedTexts()

  #expect(try storeFiles(at: url, holding: words) == [])
  for digest in digests {
    #expect(try storeFiles(at: url, holding: digest.hexEncoded) == [])
    #expect(try storeFiles(at: url, holding: digest) == [])
  }
  let database = try SQLiteDatabase(path: url.path, file: .mustExist)
  try TemporaryFolder.ofThisTest().atTheTestsEnd { await closeAndSeeItClosed(database) }
  let named: String? = try await database.read { tx in
    try tx.value("SELECT typed_copy FROM notes WHERE id = \(id)")
  }
  let parts = try #require(named).split(separator: " ").map(String.init)
  #expect(parts.first == copy)
  try #require(parts.count == 2, "the row says more of the copy: \(parts)")
  #expect(Int(parts[1]) != nil, "the row says more of the copy: \(parts)")
}

/// It takes the ten seconds that OneSQLite waits for a read.
@Test(.temporaryFolder)
func aTextThatAReadKeptInTheLogIsSaidInTheLogOfTheAppAndTakenOutByTheNextSync() async throws {
  let url = try tempStoreURL("held-log")
  let store = try await openStore(at: url)
  let id = testID()
  try await store.createNote(id: id, text: longText, now: 1)
  let reader = try SQLiteDatabase(path: url.path, file: .mustExist)
  try TemporaryFolder.ofThisTest().atTheTestsEnd { await closeAndSeeItClosed(reader) }
  let (reading, isReading) = AsyncStream<Void>.makeStream()
  let mayEnd = DispatchSemaphore(value: 0)
  defer { mayEnd.signal() }
  let read = Task {
    defer { isReading.finish() }
    return try await reader.read { tx in
      let count: Int? = try tx.value("SELECT count(*) FROM notes")
      isReading.finish()
      mayEnd.wait()
      return count
    }
  }
  for await _ in reading {}
  try await lockNote(store, id, blob: lockedBlob(longText), now: 2)
  let calledAt = Date.now

  await store.clearRemovedTexts()

  try #require(try storeFiles(at: url, holding: words) != [], "the read held nothing")
  let log = try OSLogStore(scope: .currentProcessIdentifier)
  let said = try log.getEntries(
    at: log.position(date: calledAt),
    matching: NSPredicate(format: "subsystem == 'com.newlix.notesapp' AND category == 'store'")
  ).map(\.composedMessage)
  #expect(
    said.contains { $0.contains("may still be read") && $0.contains("emptyWriteAheadLog") },
    "the log of the category store says \(said)")

  mayEnd.signal()
  #expect(try await read.value == 1)
  await syncOffline(store)
  let holding = try storeFiles(at: url, holding: words)
  #expect(holding == [])
}
