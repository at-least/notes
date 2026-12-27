import Foundation
import NotesSyncTestSupport
import OSLog
import OneSQLite
import OneSQLiteTesting
import Testing

@testable import NotesLog
@testable import NotesSync

/// What is so today: the store does not look whether its files are at their paths while it runs, so what is typed after they were
/// deleted is shown and confirmed as ever, and is gone once the app ends.
@Test(.temporaryFolder) func aSaveIsConfirmedIntoAFileThatNoPathLeadsTo() async throws {
  let path = try tempStoreURL("deleted-under-it")
  let store = try await openStore(at: path)
  try await store.createNote(id: "before", text: "before", now: 1)
  for suffix in ["", "-wal", "-shm"] {
    try FileManager.default.removeItem(atPath: path.path + suffix)
  }

  try await store.createNote(id: "after", text: "after", now: 2)

  #expect(try await store.notes().map(\.id) == ["after", "before"])
  #expect(!FileManager.default.fileExists(atPath: path.path))
  await store.database.closeGivingUpLostFiles()
  #expect(try await openStore(at: path).notes() == [])
}

/// The lines of the log's category `store` since `start`, each part as the system kept it.
private func linesOfTheStore(since start: Date) throws -> [String] {
  let log = try OSLogStore(scope: .currentProcessIdentifier)
  return try log.getEntries(
    at: log.position(date: start),
    matching: NSPredicate(format: "subsystem == 'com.newlix.notesapp' AND category == 'store'")
  ).map(\.composedMessage)
}

/// Its log holds what was typed, and the path is opened again while the first store stands, as by "Try Again".
@Test(.temporaryFolder)
func aStoreWhoseFileIsLostIsNotClosedAndSaysSoAndAnotherOpenLeavesItsLogAsItWas() async throws {
  let path = try tempStoreURL("lost-at-its-close")
  let log = URL(filePath: path.path + "-wal")
  let store = try await openStore(at: path)
  try await store.createNote(id: "typed", text: "typed", now: 1)
  try FileManager.default.removeItem(at: path)
  let left = try Data(contentsOf: log)
  let calledAt = Date.now

  #expect(await store.close() == false)

  #expect(try Data(contentsOf: log) == left)
  #expect(try await store.notes().map(\.text) == ["typed"], "the store is not open as before")
  let lost = SQLiteLostFile(path: try realPath(of: path), loss: .missing)
  let line: LogLine = "the local store was not closed: \(SQLiteClose.stillOpen(lostFiles: [lost]))"
  #expect(line.text.hasSuffix("\(lost)"))
  let said = try linesOfTheStore(since: calledAt)
  for part in line.parts { #expect(said.contains(part), "\(part) is not among \(said)") }
  for _ in 1...2 {
    let refusal = await #expect(throws: SQLiteError.self) { try await openStore(at: path) }
    guard case .logWithoutDatabase? = refusal else {
      Issue.record("refused by \(String(describing: refusal))")
      break
    }
  }
  #expect(try Data(contentsOf: log) == left)
  await store.database.closeGivingUpLostFiles()
}

/// OneSQLite names a file by its path with no link in it, and on macOS a link leads to every temporary folder.
private func realPath(of file: URL) throws -> String {
  let folder = unsafe realpath(file.deletingLastPathComponent().path, nil)
  defer { unsafe free(folder) }
  return unsafe String(cString: try #require(folder)) + "/" + file.lastPathComponent
}

/// The next clear takes out what a read or a full disk kept, and none does where a file is lost or damaged.
@Test func theLineOfAClearThatFailedPromisesAnotherOnlyWhereOneCanClear() throws {
  func failed(_ code: Int32) throws -> SQLiteError {
    try errorOfACall(.emptyWriteAheadLog, extendedCode: code, onDatabaseAt: "/d/notes.sqlite")
  }
  let lost = SQLiteLostFile(path: "/d/notes.sqlite", loss: .missing)
  let next = "until the next lock, sync or launch clears them: "
  let cases: [(error: SQLiteError, until: String)] = [
    (try failed(5), next), (try failed(13), next),
    (
      .filesAreLost([lost], log: "/d/notes.sqlite-wal"),
      "and no lock, sync or launch clears them while a file of the store is lost: "
    ),
    (
      try failed(11),
      "and no lock or sync clears them while the app runs, as a file of the store is damaged: "
    ),
    (
      try failed(522),
      "and no lock or sync clears them while the app runs, as a file of the store is damaged: "
    ),
  ]
  for (error, until) in cases {
    #expect(
      LocalStore.removedTextsAreLeft(by: error).text
        == "the text of a note locked or deleted may still be read in the store's files, \(until)\(error)"
    )
  }
}
