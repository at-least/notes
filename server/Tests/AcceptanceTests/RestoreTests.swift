import Foundation
import ServerTestSupport
import Testing

/// The one row the server holds.
private func onlyRow(_ c: Client) async throws -> WireNote {
  let page = try #require(try await c.changes(since: 0).decoded(ChangesAnswer.self))
  try #require(page.notes.count == 1, "\(page.notes)")
  return page.notes[0]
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

  /// What the server does today where its database's file is moved away under it: it goes on, and its answers are the moved
  /// file's and the log's. The save it confirms after that is in the log alone, which stays where it was. The next start says
  /// so and makes no database, and with the file back beside that log every save is there.
  @Test func savesAfterTheDatabasesFileWasMovedAwayAreInTheLogThatTheNextStartNames() async throws {
    try await withTemporaryFolder { folder in
      let database = folder.appendingPathComponent("notes.db")
      let moved = folder.appendingPathComponent("moved.db")
      try await withServer(newDatabase: database.path) { s in
        _ = try await s.client.putNote(id: noteA, base: [:], blob: blobOf("before")).versions()
        try FileManager.default.moveItem(at: database, to: moved)
        _ = try await s.client.putNote(id: noteB, base: [:], blob: blobOf("after")).versions()
        let page = try await s.client.changes(since: 0).decoded(ChangesAnswer.self)
        #expect(page?.notes.map(\.blob) == [blobOf("before"), blobOf("after")])
        #expect(try await s.client.send("GET", "/healthz").status == 200)
      }
      await #expect {
        try await withServer(database: database.path) { _ in }
      } throws: { error in
        "\(error)".hasPrefix(
          "no database is at `\(database.path)`: the file is missing or empty, and its log at ")
      }
      #expect(!FileManager.default.fileExists(atPath: database.path))
      try FileManager.default.moveItem(at: moved, to: database)
      try await withServer(database: database.path) { s in
        let page = try await s.client.changes(since: 0).decoded(ChangesAnswer.self)
        #expect(page?.notes.map(\.blob) == [blobOf("before"), blobOf("after")])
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
