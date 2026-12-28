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

/// Writes `bytes` into `file` in its place and cuts it to them, so that no moment finds it empty where they are some. With none
/// it empties the file, as the `>` of the shell does.
func overwrite(_ file: URL, with bytes: Data) throws {
  let handle = try FileHandle(forWritingTo: file)
  try handle.write(contentsOf: bytes)
  try handle.truncate(atOffset: UInt64(bytes.count))
  try handle.close()
}

/// Of a database's file, no database. More than one byte: SQLite says of a file of one that it has none, so that a look at the
/// files tells it as emptied, and a server's own look each second can come before the call that is to meet the damage.
let noDatabase = Data("no database".utf8)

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

  /// Its own file is back, and what is saved from then on can be lost all the same: another program that opened the path meanwhile
  /// can write the log, which both have, into its own file. So nothing is confirmed any more, by whichever look the loss was
  /// met, and a person looks first.
  @Test(arguments: [false, true])
  func aServerWhoseFileWasAwayTakesNoSaveOnceItIsBack(wasAnotherInItsPlace: Bool) async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      let away = folder.appendingPathComponent("away.db").path
      try await makeNewDatabase(at: path, log: silentLog)
      try await ServerProgram.run(database: path) { program async throws in
        let c = program.client
        _ = try await c.putNote(id: noteA, base: [:], blob: blobOf("before")).versions()
        try FileManager.default.moveItem(atPath: path, toPath: away)
        if wasAnotherInItsPlace {
          try Data("another".utf8).write(to: URL(fileURLWithPath: path))
        }
        #expect(try await c.putNote(id: noteB, base: [:], blob: blobOf("away")).status == 500)
        if wasAnotherInItsPlace { try FileManager.default.removeItem(atPath: path) }
        try FileManager.default.moveItem(atPath: away, toPath: path)
        for text in ["back", "back for long"] {
          let refused = try await c.putNote(id: noteB, base: [:], blob: blobOf(text))
          #expect(refused.status == 500, "\(refused.text)")
        }
        #expect(try await c.send("GET", "/healthz").status == 500)
        let ended = try await program.stop()
        #expect(ended.status == statusOfARefusedDatabase, "\(ended.log)")
        let earlier = "an earlier look at the database's files said: "
        #expect(ended.log.contains(" write note: \(earlier)"), "\(ended.log)")
        #expect(ended.lines.last?.contains(" serve: \(earlier)") == true, "\(ended.log)")
      }
      #expect(try await blobs(ofTheDatabaseAt: path) == [blobOf("before")])
    }
  }

  /// By what a server meets that the database's file was written over in its place.
  enum MeetsTheDamage: CaseIterable {
    case aRead, aWrite, aLook

    /// What stands in the file: a look tells an empty one alone.
    var bytes: Data { self == .aLook ? Data() : noDatabase }
  }

  /// A backup is written over the file in its place, whose pages and those of the log are of two moments: a save that finds each
  /// page it needs would go through, and the next start may refuse the database as damaged.
  @Test(arguments: MeetsTheDamage.allCases)
  func aServerThatMetDamageOnceConfirmsNoWriteAndAnswersNoReadAnyMore(by meets: MeetsTheDamage)
    async throws
  {
    try await withTemporaryFolder { folder in
      let database = folder.appendingPathComponent("notes.db")
      try await makeNewDatabase(at: database.path, log: silentLog)
      let backup = try Data(contentsOf: database)
      try await ServerProgram.run(database: database.path) { program async throws in
        let c = program.client
        let versions = try await c.putNote(id: noteA, base: [:], blob: blobOf("before")).versions()
        try overwrite(database, with: meets.bytes)
        let met =
          switch meets {
          case .aRead: try await c.changes(since: 0)
          case .aWrite: try await c.putKeyring(base: 0, blob: blobOf("k"))
          case .aLook: try await c.send("GET", "/healthz")
          }
        #expect(met.status == 500, "\(met.text)")
        try overwrite(database, with: backup)
        for refused in [
          try await c.putNote(id: noteB, base: [:], blob: blobOf("after")),
          try await c.deleteNote(id: noteA, base: versions),
          try await c.putKeyring(base: 0, blob: blobOf("k")),
          try await c.send("GET", "/healthz"),
        ] {
          #expect(refused.status == 500, "\(refused.text)")
        }
        // An emptied file is lost, not damaged: what is open still has its rows
        for read in [try await c.changes(since: 0), try await c.keyring()] {
          #expect(read.status == (meets == .aLook ? 200 : 500), "\(read.text)")
          if meets != .aLook { #expect(read.refusal?.hasPrefix("read ") == true, "\(read.text)") }
        }
        let log = try await program.stop().log
        let words =
          meets == .aLook
          ? "an earlier look at the database's files said: the file at `\(database.path)` was emptied, "
          : "SQLite failed ("
        #expect(log.contains(" write note: \(words)"), "\(log)")
        #expect(log.contains(". Nothing was written. This server alone may have "), "\(log)")
        #expect(
          log.contains(". Nothing was read. This server alone may have ") == (meets != .aLook),
          "\(log)")
      }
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
        for operation in ["write note", "write keyring", "look at the database's files"] {
          let line = try #require(
            log.split(separator: "\n").first {
              $0.contains(" \(operation): \(lost.words(path))")
            },
            "\(operation): \(log)")
          #expect(line.contains(" do not stop, restart or end it, and move nothing, "), "\(line)")
          #expect(
            line.contains(
              "https://github.com/at-least/one-sqlite#watch-the-files-of-an-open-database"),
            "\(line)")
          #expect(line.hasSuffix(" before the steps linked above are taken"), "\(line)")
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
