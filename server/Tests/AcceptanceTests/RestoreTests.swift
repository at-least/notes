import Foundation
import NotesStore
import ServerTestSupport
import Testing

/// The one row the server holds.
private func onlyRow(_ c: Client) async throws -> WireNote {
  let page = try #require(try await c.changes(since: 0).decoded(ChangesAnswer.self))
  try #require(page.notes.count == 1, "\(page.notes)")
  return page.notes[0]
}

/// What can happen to the files of a database under the server that has it open.
enum LostUnderTheServer: CaseIterable {
  case fileMoved, fileDeleted, fileReplaced, fileEmptied, logDeleted, logReplaced, logEmptied
  case sharedMemoryDeleted

  func happens(toTheDatabaseAt path: String) throws {
    let files = FileManager.default
    let file = URL(fileURLWithPath: path)
    let log = URL(fileURLWithPath: path + "-wal")
    let moved = path + ".moved"
    switch self {
    case .fileMoved: try files.moveItem(atPath: path, toPath: moved)
    case .fileDeleted: try files.removeItem(atPath: path)
    case .fileReplaced:
      try files.moveItem(atPath: path, toPath: moved)
      try files.copyItem(atPath: moved, toPath: path)
    case .fileEmptied: try overwrite(file, with: Data())
    case .logDeleted: try files.removeItem(at: log)
    case .logReplaced:
      try files.moveItem(atPath: log.path, toPath: moved)
      try files.copyItem(atPath: moved, toPath: log.path)
    case .logEmptied: try overwrite(log, with: Data())
    case .sharedMemoryDeleted: try files.removeItem(atPath: path + "-shm")
    }
  }

  /// Whether OneSQLite's look at the files tells it.
  var isSeen: Bool { self != .logEmptied }

  /// The words of OneSQLite's look, as they begin.
  func words(_ path: String) -> String {
    switch self {
    case .fileMoved, .fileDeleted: "nothing is at `\(path)` any more, "
    case .fileReplaced: "another file is at `\(path)`, "
    case .fileEmptied: "the file at `\(path)` was emptied, "
    case .logDeleted: "nothing is at `\(path)-wal` any more, "
    case .logReplaced: "another file is at `\(path)-wal`, "
    case .sharedMemoryDeleted: "nothing is at `\(path)-shm` any more, "
    case .logEmptied: ""
    }
  }
}

/// Writes `bytes` into `file` in its place, as `cp` does, and the `>` of the shell where they are none.
func overwrite(_ file: URL, with bytes: Data) throws {
  let handle = try FileHandle(forWritingTo: file)
  try handle.truncate(atOffset: 0)
  try handle.write(contentsOf: bytes)
  try handle.close()
}

extension ServerAcceptance {
  /// Two devices, a server, and a database that goes back to a copy: `saved` is what the copy holds, `lost` what a device
  /// saved after it. The copy is of a stopped server's file, which is then the whole database.
  @Test func aCopyPutBackTakesWhatItLostAndRefusesWhatHasNotSeenANewerSave() async throws {
    try await withTemporaryFolder { folder in
      let database = folder.appendingPathComponent("notes.db")
      let copy = folder.appendingPathComponent("copy.db")
      let (savedA, savedB) = try await withServer(newDatabase: database.path) { s in
        (
          try await s.client.putNote(id: noteA, base: [:], blob: blobOf("A saved")).versions(),
          try await s.client.putNote(id: noteB, base: [:], blob: blobOf("B saved")).versions()
        )
      }
      try FileManager.default.copyItem(at: database, to: copy)
      let (lostA, lostB) = try await withServer(database: database.path) { s in
        (
          try await s.client.putNote(id: noteA, base: savedA, blob: blobOf("A lost")).versions(),
          try await s.client.putNote(id: noteB, base: savedB, blob: blobOf("B lost")).versions()
        )
      }
      try FileManager.default.removeItem(at: database)
      try FileManager.default.copyItem(at: copy, to: database)
      try await withServer(database: database.path) { s in
        let c = s.client
        // Made from a version the copy does not have, over the older row
        let onTop = try await c.putNote(id: noteA, base: lostA, blob: blobOf("A typed on"))
        #expect(onTop.status == 200, "\(onTop.text)")

        // Another device saves B from the copy's row: its number is the one the lost save had
        let newer = try await c.putNote(id: noteB, base: savedB, blob: blobOf("B newer")).versions()
        #expect(newer.values.max() == lostB.values.max(), "the same number was to be given again")
        let refused = try await c.putNote(id: noteB, base: lostB, blob: blobOf("B typed on"))
        #expect(refused.status == 409, "\(refused.text)")
        let current = refused.decoded(ConflictAnswer.self)?.current
        #expect(current?.versions == newer)
        #expect(current?.blob == blobOf("B newer"))
      }
    }
  }

  @Test func anEmptyDatabaseTakesWhatItLostAndRefusesWhatHasNotSeenANewerSave() async throws {
    try await withTemporaryFolder { folder in
      let before = folder.appendingPathComponent("before.db").path
      let empty = folder.appendingPathComponent("empty.db").path
      let (lost, older) = try await withServer(newDatabase: before) { s in
        let older = try await s.client.putNote(id: noteA, base: [:], blob: blobOf("older"))
          .versions()
        return (
          try await s.client.putNote(id: noteA, base: older, blob: blobOf("lost")).versions(), older
        )
      }
      try await withServer(newDatabase: empty) { s in
        let c = s.client
        // A device that holds the first version types on: its save gets the number the lost one had after one more
        let first = try await c.putNote(id: noteA, base: older, blob: blobOf("typed on older"))
        let second = try await c.putNote(
          id: noteA, base: try first.versions(), blob: blobOf("typed on older again"))
        let newer = try second.versions()
        #expect(newer.values.max() == lost.values.max(), "the same number was to be given again")
        let refused = try await c.putNote(id: noteA, base: lost, blob: blobOf("typed on lost"))
        #expect(refused.status == 409, "\(refused.text)")
        let current = refused.decoded(ConflictAnswer.self)?.current
        #expect(current?.versions == newer)
        #expect(current?.blob == blobOf("typed on older again"))
        #expect(try await onlyRow(c).blob == blobOf("typed on older again"))
      }
    }
  }

  /// A device that holds the lost version puts it back under its own name, so another that has typed on from it is not
  /// refused, and the first save after it is named by the new start.
  @Test func aVersionPutBackKeepsItsName() async throws {
    try await withTemporaryFolder { folder in
      let before = folder.appendingPathComponent("before.db").path
      let empty = folder.appendingPathComponent("empty.db").path
      let lost = try await withServer(newDatabase: before) { s in
        try await s.client.putNote(id: noteA, base: [:], blob: blobOf("lost")).versions()
      }
      try await withServer(newDatabase: empty) { s in
        let c = s.client
        let back = try await c.putNote(
          id: noteA, base: lost, sameAsBase: true, blob: blobOf("lost"))
        #expect(try back.versions() == lost)
        #expect(try await onlyRow(c).versions == lost)
        let typedOn = try await c.putNote(id: noteA, base: lost, blob: blobOf("typed on"))
          .versions()
        #expect(typedOn.count == 2, "\(typedOn)")
        #expect(typedOn.filter { lost.keys.contains($0.key) } == lost, "\(typedOn)")
      }
    }
  }

  /// The last save before the move is in the log alone, beside the empty place. While the file is away nothing is confirmed. With
  /// it back at its path the server goes on as before, ends as ever, and the next start has every save that was confirmed.
  @Test func aSaveIsRefusedWhileTheDatabasesFileIsAwayAndGoesThroughOnceItIsBack() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      let away = folder.appendingPathComponent("away.db").path
      try await makeNewDatabase(at: path, log: silentLog)
      try await ServerProgram.run(database: path) { program async throws in
        let c = program.client
        _ = try await c.putNote(id: noteA, base: [:], blob: blobOf("before")).versions()
        try FileManager.default.moveItem(atPath: path, toPath: away)
        #expect(try await c.putNote(id: noteB, base: [:], blob: blobOf("away")).status == 500)
        try FileManager.default.moveItem(atPath: away, toPath: path)
        #expect(try await c.send("GET", "/healthz").status == 200)
        _ = try await c.putNote(id: noteB, base: [:], blob: blobOf("back")).versions()
        let ended = try await program.stop()
        #expect(ended.status == 0, "\(ended.log)")
      }
      #expect(try await blobs(ofTheDatabaseAt: path) == [blobOf("before"), blobOf("back")])
    }
  }

  /// Another program can have written the log into the other file while that was there, and a close would write it into this one:
  /// a person looks first, though the file is back.
  @Test func aServerThatSawAnotherFileInThePlaceIsNotWellThoughItsOwnIsBackAndTakesSaves()
    async throws
  {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      let away = folder.appendingPathComponent("away.db").path
      try await makeNewDatabase(at: path, log: silentLog)
      try await ServerProgram.run(database: path) { program async throws in
        let c = program.client
        _ = try await c.putNote(id: noteA, base: [:], blob: blobOf("before")).versions()
        try FileManager.default.moveItem(atPath: path, toPath: away)
        try Data("another".utf8).write(to: URL(fileURLWithPath: path))
        #expect(try await c.putNote(id: noteB, base: [:], blob: blobOf("away")).status == 500)
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.moveItem(atPath: away, toPath: path)
        _ = try await c.putNote(id: noteB, base: [:], blob: blobOf("back")).versions()
        #expect(try await c.send("GET", "/healthz").status == 500)
        let ended = try await program.stop()
        #expect(ended.status == statusOfARefusedDatabase, "\(ended.log)")
        #expect(
          ended.lines.last?.contains(" serve: an earlier look at the database's files said: ")
            == true,
          "\(ended.log)")
      }
      #expect(try await blobs(ofTheDatabaseAt: path) == [blobOf("before"), blobOf("back")])
    }
  }

  /// The blobs that a server on the database at `path`, started for this, answers.
  private func blobs(ofTheDatabaseAt path: String) async throws -> [Data?] {
    try await withServer(database: path) { s in
      let page = try await s.client.changes(since: 0).decoded(ChangesAnswer.self)
      return try #require(page).notes.map(\.blob)
    }
  }

  /// PLAN.md, "A database that goes back", says it by these rows. No save, deletion or keyring is confirmed into a file that is
  /// gone, and `/healthz` says it to whoever watches, but where OneSQLite's look does not tell the loss. An emptied file is read
  /// where a connection has a page neither in its memory nor in the log.
  @Test(arguments: LostUnderTheServer.allCases)
  func aServerWhoseFilesWereLostUnderItConfirmsNoWriteAndSaysWhatWasLost(
    lost: LostUnderTheServer
  ) async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await makeNewDatabase(at: path, log: silentLog)
      try await ServerProgram.run(database: path) { program async throws in
        let c = program.client
        let versions = try await c.putNote(id: noteA, base: [:], blob: blobOf("before")).versions()
        #expect(try await c.send("GET", "/healthz").text == "ok\n")
        try lost.happens(toTheDatabaseAt: path)
        // The note's put first: after a loss that is not told, its deletion stands on what the log had
        let writes = [
          (try await c.putNote(id: noteB, base: [:], blob: blobOf("after")), "write note"),
          (try await c.deleteNote(id: noteA, base: versions), "write note"),
          (try await c.putKeyring(base: 0, blob: blobOf("k")), "write keyring"),
        ]
        let health = try await c.send("GET", "/healthz")
        guard lost.isSeen else {
          #expect(writes.allSatisfy { $0.0.status == 200 })
          #expect(health.status == 200)
          return
        }
        for (answer, operation) in writes {
          #expect(answer.status == 500, "\(answer.text)")
          #expect(answer.refusal == operation, "\(answer.text)")
        }
        #expect(health.status == 500, "\(health.text)")
        let changes = try await c.changes(since: 0)
        if lost == .fileEmptied {
          #expect(changes.status == 500, "\(changes.text)")
        } else {
          let page = changes.decoded(ChangesAnswer.self)
          #expect(page?.notes.map(\.blob) == [blobOf("before")], "\(changes.text)")
          #expect(try await c.keyring().keyring() == nil)
        }
        let log = try await program.stop().log
        // The keyring's put reads a page that is gone with the bytes, so it fails before it comes to the look
        let looked =
          lost == .fileEmptied
          ? ["write note", "look at the database's files"]
          : ["write note", "write keyring", "look at the database's files"]
        for operation in looked {
          let line = try #require(
            log.split(separator: "\n").first {
              $0.contains(" \(operation): \(lost.words(path))")
            },
            "\(operation): \(log)")
          #expect(line.contains(" do not stop, restart or end it, and move nothing, "), "\(line)")
          #expect(
            line.hasSuffix(
              "https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database are taken"
            ), "\(line)")
          #expect(line.contains(" Nothing was written. ") == operation.hasPrefix("write"))
        }
      }
    }
  }

  /// The last saves of a database that is served are in its `-wal` alone, and a snapshot is taken of such a one.
  @Test func aCopyTakenWhileTheServerRunsHoldsTheSaveThatIsInTheLogAlone() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      let copy = folder.appendingPathComponent("copy.db").path
      let last = blobOf("the last save")
      let saved = try await withServer(newDatabase: path) { s in
        let versions = try await s.client.putNote(id: noteA, base: [:], blob: last).versions()
        for suffix in ["", "-wal", "-shm"] {
          try FileManager.default.copyItem(atPath: path + suffix, toPath: copy + suffix)
        }
        return versions
      }
      let withoutTheLog = try Data(contentsOf: URL(fileURLWithPath: copy))
      try #require(withoutTheLog.range(of: last) == nil, "the save was to be in the -wal alone")
      try await withServer(database: copy) { s in
        let row = try await onlyRow(s.client)
        #expect(row.versions == saved)
        #expect(row.blob == last)
      }
    }
  }
}
