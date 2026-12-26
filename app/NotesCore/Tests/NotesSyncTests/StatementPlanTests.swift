import Foundation
import NotesAPI
import NotesCrypto
import NotesSyncTestSupport
import OneSQLite
import OneSQLiteTesting
import Testing

@testable import NotesSync

private let everyLivingNote = "SEARCH notes USING INDEX notes_list (deleted=?)"

/// The lines of the plans that can be of a table read whole, each with the statements that have it. OneSQLite's README says
/// which lines those are, under "Ask a statement's plan", and that a DELETE of all rows has none. The first condition is this
/// store's own: the index is looked through for `deleted` alone, so it gives every living note.
private func wholeReads(in statements: [StatementWithPlan]) throws -> [String: [String]] {
  let ofTheCallsOwnList: Set = [
    "SCAN json_each VIRTUAL TABLE INDEX 1:", "SEARCH json_each VIRTUAL TABLE INDEX 1:",
  ]
  var found: [String: [String]] = [:]
  for statement in statements {
    for line in try statement.plan where !ofTheCallsOwnList.contains(line) {
      let isMinOrMax = line.hasPrefix("SEARCH ") && !line.contains(" USING ")
      if line == everyLivingNote || line.hasPrefix("SCAN ") || line.contains(" AUTOMATIC ")
        || isMinOrMax
      {
        found[line, default: []].append(statement.sql)
      }
    }
  }
  return found
}

/// What the store does for the app and for the sync, each way that has a statement of its own. A function that is new in
/// `LocalStore` is called here too. Left out is the opening, which reads no table but SQLite's own list of them.
private func everythingAStoreDoes(_ store: LocalStore) async throws {
  func id(_ number: Int) -> String { "note-\(number)" }
  let versions = try SavedVersions(json: #"{"e1":1}"#)
  func stored(_ number: Int) async throws -> StoredNote {
    try #require(try await store.storedNote(id: id(number)))
  }
  let locked = try makeLockedNote("another device's", password: "lock password 12").blob
  let relocked = try makeLockedNote("another device's", password: "lock password 13").blob
  let content = Content.text("pulled")

  // A walk of two pages, the last with its sweep
  for page in [
    WalkPage(ids: [id(1), id(2)], isFirst: true, isLast: false),
    WalkPage(ids: [id(3)], isFirst: false, isLast: true),
  ] {
    _ = try await store.writePullPage(naming: page.ids, resume: 1, epoch: "e1", walk: page) { _ in
      page.ids.map { .insert(id: $0, content, base: versions, editedAt: 1) }
    }
  }
  _ = try await store.pullPoint()
  let copy = ConflictCopy(id: "copy", content: content, editedAt: 1, met: versions)
  let edits: [(Edit, ConflictCopy?)] = [
    (.accepted(on: versions), nil), (.ownSave(on: versions), nil), (.stand(on: versions), nil),
    (.keep(on: versions, as: .edited), nil), (.take(content, on: versions, editedAt: 2), copy),
    (.take(.locked(locked), on: versions, editedAt: 2), nil), (.remove, nil),
  ]
  for (edit, copy) in edits {
    try #require(
      try await store.writePushAnswer(.change(read: try await stored(1), edit, copy: copy)))
  }

  try await store.createNote(id: id(4), text: "", now: 3)
  try #require(try await store.discardEmptyNote(id: id(4), now: 3))
  try await store.createNote(id: id(5), text: "a", now: 3)
  try await editNote(store, id(5), to: "b", now: 4)
  _ = try await store.writeEdit(
    id: id(5), .plain("c"), typedOver: .text("another"), bringsBack: false, now: 5, timeZone: .gmt)
  _ = try await store.writeEdit(
    id: id(6), .plain("c"), typedOver: .text("gone"), bringsBack: true, now: 5, timeZone: .gmt)
  let sent = try #require(
    try await store.recordSending(of: id(5)) { _ in .live(Data("sealed".utf8)) })
  try await store.forgetSending(try #require(sent.hash), of: id(5))
  _ = try await store.waitingNoteIDs()
  _ = try await store.notes()

  // A pushed note's delete keeps its row, and one that was never pushed goes
  for number in [2, 5] {
    let deleted = try #require(try await deleteNote(store, id(number), now: 6))
    try #require(try await store.restore(deleted, timeZone: .gmt) == .broughtBack)
    try #require(try await store.restore(deleted, timeZone: .gmt) == .isThereAlready)
    try await editNote(store, id(number), to: "other", now: 7)
    let last = try await store.restore(deleted, timeZone: .gmt)
    guard case .keptInCopy = last else {
      Issue.record("\(last)")
      return
    }
  }

  // What is typed over another device's lock goes into a copy, and then into the same one
  try #require(
    try await store.writePushAnswer(
      .change(
        read: try await stored(3), .take(.locked(locked), on: versions, editedAt: 8), copy: nil)))
  for (text, before) in [("typed", Content.text("pulled")), ("typed on", .text("typed"))] {
    let answer = try await store.writeEdit(
      id: id(3), .plain(text), typedOver: before, bringsBack: false, now: 9, timeZone: .gmt)
    guard case .keptInCopy = answer else {
      Issue.record("\(answer)")
      return
    }
  }
  _ = try await store.noteLockedBesideItsPlainTyping(id: id(3))
  let held = try #require(try await deleteNote(store, id(3), now: 9))
  _ = try await store.restore(held, timeZone: .gmt)
  _ = try await store.restore(held, timeZone: .gmt)
  try #require(try await store.sealPlainNote(id: id(3), now: 10) { _ in locked }.isSealed)
  _ = try await store.lockedNoteIDs()
  let change = BlobChange(id: id(3), expected: locked, blob: relocked)
  try #require(try await store.rewrapLockedBlobs([change]).count == 1)
  _ = try await store.rewrapLockedBlobsAnsweringTheOthers([change])
}

/// The store holds every note of the person's, so a statement that reads them all takes as long as they are many.
@Test(.temporaryFolder) func noStatementOfTheStoreReadsAllOfATableButThoseThatAreTo() async throws {
  let store = try await openStore(at: tempStoreURL("plans"))
  let statements = try await statementsWithPlans(runOn: store.database) {
    try await everythingAStoreDoes(store)
  }
  let read = try wholeReads(in: statements)
  let expected = [
    // At most the revision counter and the three rows of the pull point
    "SCAN sync_state": ["SELECT key, value FROM sync_state"],
    // The index holds the notes that wait alone, and each of them goes up
    "SCAN notes USING INDEX notes_push": [
      "SELECT id FROM notes WHERE waiting != 'no' ORDER BY base != :value1, edited_at, id"
    ],
    // For a password change alone, which seals every locked note anew
    "SCAN notes": [
      "SELECT id FROM notes WHERE blob IS NOT NULL ORDER BY edited_at DESC, id"
    ],
    // The sweep at the end of a walk asks of each note whether the walk met it, and the list shows every note
    everyLivingNote: [
      """
      UPDATE notes SET waiting = 'lost'
      WHERE deleted = 0 AND base != :value1 AND waiting = 'no'
        AND id NOT IN (SELECT id FROM resync_seen)
      """,
      "SELECT id, text, blob, edited_at, waiting FROM notes WHERE deleted = 0 ORDER BY edited_at DESC, id",
    ],
  ]
  #expect(
    read == expected,
    "a statement that reads all of a table is given an index, or is named here with why it is to")
}
