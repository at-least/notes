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

private func lockedBlob(_ text: String, id: String) throws -> Data {
  try makeLockedNoteData(text, id: id, password: "lock password 12").blob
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
  try await lockNote(store, id, blob: lockedBlob(text, id: id), now: 2)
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

  await server.overwriteRow(
    id: id, version: 2, deleted: false, blob: try lockedBlob(longText, id: id))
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
  _ = try #require(try await store.deleteNote(id: id, now: 2))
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
  let blob = try lockedBlob(longText, id: id)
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

/// OneSQLite writes zeros over what it removes, so the store's file is written here by the system's SQLite, as the
/// builds that used it wrote it.
@Test(.temporaryFolder)
func theFirstOpenOfAStoreTheSystemsSQLiteWroteVacuumsTheTextOutOfItsFreePages() async throws {
  let url = try tempStoreURL("system-sqlite")
  let made = try await openStore(at: url)
  let id = testID()
  try await made.createNote(id: id, text: longText, now: 1)
  await made.close()
  let program = Process()
  program.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
  program.arguments = [
    url.path,
    "UPDATE notes SET text = NULL, blob = x'02'; DELETE FROM sync_state WHERE key = 'vacuumed';",
  ]
  try program.run()
  program.waitUntilExit()
  try #require(program.terminationStatus == 0, "/usr/bin/sqlite3 did not write \(url.path)")
  try #require(
    try storeFiles(at: url, holding: words) == [""], "the system's SQLite left no text behind")

  let store = try await openStore(at: url)

  #expect(try await store.note(id: id)?.blob == Data([2]))
  let holding = try storeFiles(at: url, holding: words)
  #expect(holding == [])
  let mark: String? = try await withFile(url, file: .mustExist) { db in
    try await db.read { tx in try tx.value("SELECT value FROM sync_state WHERE key = 'vacuumed'") }
  }
  #expect(mark == "1", "each later call would vacuum the file again")
}

/// It takes the ten seconds that OneSQLite waits for a read.
@Test(.temporaryFolder)
func aTextThatAReadKeptInTheLogIsSaidInTheLogOfTheAppAndTakenOutByTheNextSync() async throws {
  let url = try tempStoreURL("held-log")
  let store = try await openStore(at: url)
  let id = testID()
  try await store.createNote(id: id, text: longText, now: 1)
  let reader = try SQLiteDatabase(path: url.path, file: .mustExist)
  try TemporaryFolder.ofThisTest().atTheTestsEnd { await reader.close() }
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
  try await lockNote(store, id, blob: lockedBlob(longText, id: id), now: 2)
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
