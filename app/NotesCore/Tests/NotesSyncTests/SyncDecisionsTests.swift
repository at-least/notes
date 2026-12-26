import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSyncTestSupport
import Testing

@testable import NotesSync

private let key = NotesCrypto.makeMasterKey()
private let noteID = "aaaaaaaa-0000-4000-8000-000000000000"
private let lockHere = LockedNote(bytes: Data([0x03, 9]))
private let lockThere = LockedNote(bytes: Data([0x03, 8]))
/// Of a form that a later build makes.
private let laterLock = LockedNote(bytes: Data([0x05, 8]))

private func sealed(_ text: String, id: String = noteID, under key: SymmetricKey = key) throws
  -> NoteContent
{
  .live(try NotesCrypto.encryptNote(text, id: id, key: key))
}

private func sealed(_ locked: LockedNote, id: String = noteID, under key: SymmetricKey = key) throws
  -> NoteContent
{
  .live(try NotesCrypto.encryptLockedNote(locked, id: id, key: key))
}

private func note(
  _ body: StoredNote.Body = .living(.text("here")), base: SavedVersions,
  _ waiting: Waiting = .edited, sent: [SentHash] = []
) -> StoredNote {
  StoredNote(
    id: noteID, body: body, updatedAt: 100, base: base, waiting: waiting, sent: sent,
    typedCopy: nil, revision: 7)
}

private func note(
  _ body: StoredNote.Body = .living(.text("here")), _ waiting: Waiting = .edited,
  sent: [SentHash] = []
) throws -> StoredNote {
  note(body, base: try base, waiting, sent: sent)
}

private func note(_ waiting: Waiting) throws -> StoredNote {
  try note(.living(.text("here")), waiting)
}

private func row(_ versions: SavedVersions, _ content: NoteContent) -> NoteRow {
  NoteRow(id: noteID, versions: versions, content: content, updatedAt: 55)
}

/// The edit and the copy that a row makes of a note.
private struct Decided: Equatable {
  var edit: Edit
  var copy: ConflictCopy?
}

private func decided(_ write: NoteWrite, over read: StoredNote) throws -> Decided {
  guard case .change(read, let edit, let copy) = write else {
    throw DidNot("the write was to change the note as it was read, and was \(write)")
  }
  return Decided(edit: edit, copy: copy)
}

private func met(_ read: StoredNote, by row: NoteRow) throws -> Decided {
  try decided(
    SyncDecisions.write(over: read, row: row, key: key, timeZone: .gmt, newID: { "copy" }),
    over: read)
}

private func answered(_ read: StoredNote, _ outcome: PutNoteOutcome) throws -> Decided {
  try decided(
    SyncDecisions.answerWrite(
      sent: read, outcome: outcome, key: key, timeZone: .gmt, newID: { "copy" }), over: read)
}

private func pulled(_ local: [StoredNote], _ rows: NoteRow...) throws -> [NoteWrite] {
  try SyncDecisions.pullWrites(
    local: Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) }), rows: rows, key: key,
    timeZone: .gmt, newID: { "copy" })
}

private var base: SavedVersions { get throws { try saved(["e1": 2]) } }
private var newer: SavedVersions { get throws { try saved(["e1": 2, "e2": 3]) } }
private var older: SavedVersions { get throws { try saved(["e1": 1]) } }
private var parted: SavedVersions { get throws { try saved(["e1": 1, "e2": 2]) } }
private var both: SavedVersions { get throws { try saved(["e1": 2, "e2": 2]) } }

@Test(
  arguments: try [
    (base, base, RowStanding.same), (newer, base, .newer), (saved(["e1": 3]), base, .newer),
    (older, base, .serverWentBack), (base, newer, .serverWentBack), (parted, base, .parted),
    // A number says nothing beside one of another epoch
    (saved(["e2": 1]), base, .parted), (saved(["e2": 9]), base, .parted), (base, .none, .newer),
  ])
func aRowStandsToABaseByEachEpochsNumber(
  row: SavedVersions, base: SavedVersions, standing: RowStanding
) {
  #expect(RowStanding(of: row, to: base) == standing)
}

@Test(arguments: [Waiting.no, .lost, .rewrapped])
func aNoteWithNoEditTakesANewerRowAndGoesWithADeletedOne(_ waiting: Waiting) throws {
  for body: StoredNote.Body in [.living(.text("here")), .living(.locked(lockHere))] {
    let read = try note(body, waiting)
    #expect(
      try met(read, by: row(newer, sealed("there")))
        == Decided(edit: .take(.text("there"), on: newer, editedAt: 55)))
    #expect(
      try met(read, by: row(newer, sealed(lockThere)))
        == Decided(edit: .take(.locked(lockThere), on: newer, editedAt: 55)))
    #expect(try met(read, by: row(newer, .deleted)) == Decided(edit: .remove))
  }
}

/// It goes up as the version it is.
@Test func aNoteWithNoEditStaysAndGoesUpAgainWhereTheServerWentBack() throws {
  for content in [try sealed("an older text"), .deleted, try sealed(lockThere)] {
    #expect(
      try met(note(.no), by: row(older, content)) == Decided(edit: .keep(on: base, as: .lost)))
  }
}

@Test func aNoteWithNoEditStandsOnTheRowOfItsOwnVersionWithoutOpeningIt() throws {
  let unreadable = try sealed("there", under: NotesCrypto.makeMasterKey())
  #expect(try met(note(.no), by: row(base, unreadable)) == Decided(edit: .stand(on: base)))
  #expect(try pulled([note(.no)], row(base, unreadable)) == [], "a pull wrote what stands already")
}

/// The table of PLAN.md, "What a sync decides", for each note it is for: one with an edit, and one without where the two
/// parted. The base of a note that waits covers no row that it meets (`aRefusedPutWhoseBaseCoversTheRowIsABadAnswer`).
private func meetings() throws -> [(
  waiting: Waiting, versions: SavedVersions, both: SavedVersions
)] {
  try [
    (.edited, newer, newer), (.edited, parted, both),
    (.no, parted, both), (.lost, parted, both), (.rewrapped, parted, both),
  ]
}

@Test(arguments: try meetings())
func theSameContentOnBothSidesStandsOnTheRowsVersions(
  waiting: Waiting, versions: SavedVersions, both: SavedVersions
) throws {
  #expect(
    try met(note(waiting), by: row(versions, sealed("here")))
      == Decided(edit: .stand(on: versions)))
  #expect(
    try met(note(.living(.locked(lockHere)), waiting), by: row(versions, sealed(lockHere)))
      == Decided(edit: .stand(on: versions)))
}

@Test(arguments: try meetings())
func twoTextsStayTheRowsInACopyDatedByIt(
  waiting: Waiting, versions: SavedVersions, both: SavedVersions
) throws {
  let read = try note(.living(.text("# Trip\nhere")), waiting)
  #expect(
    try met(read, by: row(versions, sealed("there")))
      == Decided(
        edit: .keep(on: both, as: .edited),
        copy: ConflictCopy(
          id: "copy", content: .text("Conflicted copy of “Trip”, 1970-01-01 00:00\n\nthere"),
          editedAt: 55, met: versions)))
}

@Test(arguments: try meetings())
func aLivingNoteStaysOverADeletedRow(
  waiting: Waiting, versions: SavedVersions, both: SavedVersions
) throws {
  for body: StoredNote.Body in [.living(.text("here")), .living(.locked(lockHere))] {
    #expect(
      try met(note(body, waiting), by: row(versions, .deleted))
        == Decided(edit: .keep(on: both, as: .edited)))
  }
}

@Test(arguments: try meetings().filter { $0.waiting == .edited })
func aWaitingDeleteTakesALivingRowAndEndsAtADeletedOne(
  waiting: Waiting, versions: SavedVersions, both: SavedVersions
) throws {
  let read = try note(.deleted)
  #expect(
    try met(read, by: row(versions, sealed("there")))
      == Decided(edit: .take(.text("there"), on: versions, editedAt: 55)))
  #expect(
    try met(read, by: row(versions, sealed(lockThere)))
      == Decided(edit: .take(.locked(lockThere), on: versions, editedAt: 55)))
  #expect(try met(read, by: row(versions, .deleted)) == Decided(edit: .remove))
}

@Test(arguments: try meetings())
func aTextMeetingALockTakesItAndGoesIntoACopy(
  waiting: Waiting, versions: SavedVersions, both: SavedVersions
) throws {
  #expect(
    try met(note(.living(.text("# Trip\nhere")), waiting), by: row(versions, sealed(lockThere)))
      == Decided(
        edit: .take(.locked(lockThere), on: versions, editedAt: 55),
        copy: ConflictCopy(
          id: "copy",
          content: .text("Conflicted copy of “Trip”, 1970-01-01 00:00\n\n# Trip\nhere"),
          editedAt: 55, met: versions)))
}

@Test(arguments: try meetings())
func aLockMeetingATextStaysAndTheTextGoesIntoACopyNamedByItself(
  waiting: Waiting, versions: SavedVersions, both: SavedVersions
) throws {
  #expect(
    try met(
      note(.living(.locked(lockHere)), waiting), by: row(versions, sealed("# There\nplain")))
      == Decided(
        edit: .keep(on: both, as: .edited),
        copy: ConflictCopy(
          id: "copy",
          content: .text("Conflicted copy of “There”, 1970-01-01 00:00\n\n# There\nplain"),
          editedAt: 55, met: versions)))
}

@Test(arguments: try meetings())
func aLockMeetingAnotherLockStaysAndTheOtherGoesIntoALockedCopyDatedByTheRow(
  waiting: Waiting, versions: SavedVersions, both: SavedVersions
) throws {
  #expect(
    try met(note(.living(.locked(lockHere)), waiting), by: row(versions, sealed(lockThere)))
      == Decided(
        edit: .keep(on: both, as: .edited),
        copy: ConflictCopy(
          id: "copy", content: .locked(lockThere.asConflictCopy()), editedAt: 55, met: versions)))
}

/// Nothing takes its place on the server, and no copy of it goes up: what is here goes into the copy.
@Test(arguments: try meetings())
func aLockMeetingOneOfAFormThisBuildDoesNotKnowTakesItAndGoesIntoALockedCopy(
  waiting: Waiting, versions: SavedVersions, both: SavedVersions
) throws {
  #expect(
    try met(note(.living(.locked(lockHere)), waiting), by: row(versions, sealed(laterLock)))
      == Decided(
        edit: .take(.locked(laterLock), on: versions, editedAt: 55),
        copy: ConflictCopy(
          id: "copy", content: .locked(lockHere.asConflictCopy()), editedAt: 55, met: versions)))
}

@Test func aLockOfAFormThisBuildDoesNotKnowIsPulledAsItCameAndMetAgainItIsTheSame() throws {
  #expect(
    try pulled([], row(newer, sealed(laterLock)))
      == [.insert(id: noteID, .locked(laterLock), base: newer, editedAt: 55)])
  #expect(try pulled([note(.living(.locked(laterLock)), .no)], row(base, sealed(laterLock))) == [])
  #expect(
    try met(note(.living(.locked(laterLock)), .no), by: row(parted, sealed(laterLock)))
      == Decided(edit: .stand(on: parted)))
  #expect(
    try met(note(.living(.locked(laterLock)), .no), by: row(newer, .deleted))
      == Decided(edit: .remove))
}

/// Whatever the row's versions say: the text was typed on since.
@Test func aRowThatHoldsABlobThisDeviceSentIsItsOwnSave() throws {
  let blob = try NotesCrypto.encryptNote("typed first", id: noteID, key: key)
  let sent = [SentHash(of: Data([1])), SentHash(of: blob)]
  let bodies: [StoredNote.Body] = [
    .living(.text("typed on")), .living(.locked(lockHere)), .deleted,
  ]
  for body in bodies {
    for waiting: Waiting in [.edited, .rewrapped, .lost] {
      #expect(
        try answered(note(body, waiting, sent: sent), .conflict(current: row(parted, .live(blob))))
          == Decided(edit: .ownSave(on: parted)))
    }
    #expect(
      try answered(note(body, sent: [sent[0]]), .conflict(current: row(parted, .live(blob))))
        != Decided(edit: .ownSave(on: parted)), "a blob that was not sent")
  }
}

@Test func anOwnSaveMetAgainThatHoldsWhatTheNoteDoesIsAnAcceptedPut() throws {
  let contents: [(Content, NoteContent)] = try [
    (.text("here"), sealed("here")), (.locked(lockHere), sealed(lockHere)),
  ]
  for (held, sent) in contents {
    guard case .live(let blob) = sent else { throw DidNot("a sealed content is no blob") }
    for waiting: Waiting in [.edited, .rewrapped, .lost] {
      #expect(
        try answered(
          note(.living(held), waiting, sent: [SentHash(of: blob)]),
          .conflict(current: row(parted, sent))) == Decided(edit: .accepted(on: parted)))
    }
  }
}

@Test func anAcceptedPutStandsTheNoteOnTheVersionsItMade() throws {
  #expect(try answered(note(), .applied(newer)) == Decided(edit: .accepted(on: newer)))
  #expect(try answered(note(.deleted), .applied(newer)) == Decided(edit: .accepted(on: newer)))
}

/// The id in a blob's authenticated data is the one this device put, never one that an answer names.
@Test func aRefusedPutThatNamesAnotherNoteIsABadAnswer() throws {
  let other = "bbbbbbbb-0000-4000-8000-000000000000"
  let named = NoteRow(id: other, versions: try newer, content: .deleted, updatedAt: 55)
  #expect(throws: RuledOutAnswer.rowOfAnotherNote(asked: noteID, named: other)) {
    try answered(note(), .conflict(current: named))
  }
}

/// The server takes a put whose base covers the row's versions. Met as another device's save, such a row would leave one
/// more copy of its text at each sync.
@Test func aRefusedPutWhoseBaseCoversTheRowIsABadAnswer() throws {
  let there = try sealed("there")
  let sent = try NotesCrypto.encryptNote("sent", id: noteID, key: key)
  let reads = try [
    note(), note(.deleted), note(.living(.locked(lockHere)), .rewrapped), note(.lost),
    note(sent: [SentHash(of: sent)]),
  ]
  for read in reads {
    for versions in [try base, try older] {
      for content in [there, .deleted, .live(sent)] {
        #expect(
          throws: RuledOutAnswer.rowCoveredByTheBaseOfAWaitingNote(
            note: noteID, base: read.base, row: versions), "\(read.waiting)"
        ) {
          try answered(read, .conflict(current: row(versions, content)))
        }
      }
    }
  }
}

/// Whoever asks for the decision. Its text sealed under another password would never go up, as the note would stop waiting,
/// or would go up as the version it was not made from.
@Test(arguments: [Waiting.edited, .rewrapped, .lost])
func aNoteThatWaitsIsNotDecidedOverARowThatItsBaseCovers(_ waiting: Waiting) throws {
  let read = try note(.living(.locked(lockHere)), waiting)
  for versions in [try base, try older] {
    let refusal = #expect(throws: RuledOutAnswer.self) {
      try met(read, by: row(versions, sealed(lockThere)))
    }
    #expect(
      refusal
        == .rowCoveredByTheBaseOfAWaitingNote(note: noteID, base: read.base, row: versions))
  }
}

@Test func aCopysIDIsDrawnOnlyForACopy() throws {
  var drawn = 0
  func draw() -> String {
    drawn += 1
    return "copy"
  }
  for content in [try sealed("here"), .deleted] {
    for versions in [try newer, try parted] {
      _ = try SyncDecisions.write(
        over: note(), row: row(versions, content), key: key, timeZone: .gmt, newID: draw)
    }
  }
  #expect(drawn == 0)
}

@Test func aRowTheKeyCannotOpenEndsTheSyncWhereItsContentIsTakenOrCompared() throws {
  let refusal = SyncEnd.undecryptable(id: noteID, versions: try newer, editedAt: 55)
  let ofAnotherKind = try NotesCrypto.encryptNote("there", id: noteID, key: key).dropFirst()
  for unreadable in [
    try sealed("there", under: NotesCrypto.makeMasterKey()), try sealed("there", id: "another-id"),
    try sealed(lockThere, under: NotesCrypto.makeMasterKey()),
    try sealed(lockThere, id: "another-id"), .live(Data([0x02]) + ofAnotherKind),
  ] {
    for read in try [note(), note(.deleted), note(.no), note(.living(.locked(lockHere)))] {
      #expect(throws: refusal) { try met(read, by: row(newer, unreadable)) }
    }
    #expect(throws: refusal) { try pulled([], row(newer, unreadable)) }
  }
}

/// A note on no version whose delete would leave nothing to push: the page's row is decided as a refused put's is.
@Test func aPagesRowMeetsAWaitingNoteOnNoVersion() throws {
  let blob = try NotesCrypto.encryptNote("here", id: noteID, key: key)
  let reads = [
    note(base: .none), note(.deleted, base: .none, sent: [SentHash(of: Data([1]))]),
    note(base: .none, sent: [SentHash(of: blob)]),
    note(.living(.locked(lockHere)), base: .none, sent: [SentHash(of: blob)]),
  ]
  for read in reads {
    for content in [NoteContent.live(blob), try sealed("there"), .deleted] {
      let there = row(try newer, content)
      #expect(
        try pulled([read], there).map { try decided($0, over: read) }
          == [try answered(read, .conflict(current: there))])
    }
  }
}

@Test func aPageLeavesAWaitingNoteToItsPushAndDoesNotOpenTheRow() throws {
  let unreadable = try sealed("there", under: NotesCrypto.makeMasterKey())
  for waiting: Waiting in [.edited, .rewrapped, .lost] {
    #expect(try pulled([note(waiting)], row(newer, unreadable)) == [])
    #expect(try pulled([note(waiting)], row(newer, .deleted)) == [])
  }
}

@Test func aPagesRowForANoteThatIsNotHereIsInsertedUnlessItIsDeleted() throws {
  #expect(try pulled([], row(newer, .deleted)) == [])
  #expect(
    try pulled([], row(newer, sealed("there")))
      == [.insert(id: noteID, .text("there"), base: newer, editedAt: 55)])
  #expect(
    try pulled([], row(newer, sealed(lockThere)))
      == [.insert(id: noteID, .locked(lockThere), base: newer, editedAt: 55)])
}

/// Each row is decided against the note as it was read, which a second row of it would not find.
@Test func aPageThatNamesANoteTwiceIsAProblemOfTheServer() throws {
  for local in [[], [try note(.no)]] {
    #expect(throws: RuledOutAnswer.pageNamingANoteTwice(note: noteID)) {
      try pulled(local, row(newer, sealed("v3")), row(saved(["e1": 2, "e2": 4]), sealed("v4")))
    }
  }
}

@Test func whatALandedWriteLeavesToGoUpIsSaidByOneRule() throws {
  let copy = ConflictCopy(id: "copy", content: .text("there"), editedAt: 55, met: try newer)
  let edits: [(edit: Edit, waits: Bool)] = [
    (.accepted(on: try newer), false), (.ownSave(on: try newer), true),
    (.stand(on: try newer), false),
    (.keep(on: try newer, as: .edited), true), (.keep(on: try base, as: .lost), true),
    (.take(.text("there"), on: try newer, editedAt: 55), false), (.remove, false),
  ]
  for (edit, waits) in edits {
    #expect(try NoteWrite.change(read: note(), edit, copy: nil).leavesSomethingWaiting == waits)
    #expect(try NoteWrite.change(read: note(), edit, copy: copy).leavesSomethingWaiting)
  }
  let inserted = NoteWrite.insert(id: noteID, .text("there"), base: try newer, editedAt: 55)
  #expect(!inserted.leavesSomethingWaiting)
}

@Test func aNoteGoesUpAsWhatItIs() throws {
  #expect(try SyncDecisions.wireContent(of: note(.deleted), key: key) == .deleted)
  guard
    case .live(let lockedBlob) = try SyncDecisions.wireContent(
      of: note(.living(.locked(lockHere))), key: key)
  else { throw DidNot("a locked note's push sent no blob") }
  #expect(try NotesCrypto.decryptLockedNote(lockedBlob, id: noteID, key: key) == lockHere)
  guard case .live(let blob) = try SyncDecisions.wireContent(of: note(), key: key) else {
    throw DidNot("a plain note's push sent no blob")
  }
  #expect(try NotesCrypto.decryptNote(blob, id: noteID, key: key) == "here")
}

/// By their bytes, not by the numbers in them: the form of the server's file and of the logs of both.
@Test func versionsAreWrittenWithTheirEpochsInOrder() throws {
  #expect(
    try saved(["e2": 1, "e10": 2, "9f": 3, "10a": 4]).json == #"{"10a":4,"9f":3,"e10":2,"e2":1}"#)
}

@Test(arguments: [
  #"{"":1}"#, #"{"E1":1}"#, #"{"e-1":1}"#, #"{"e1":0}"#, #"{"e1":-1}"#,
  "{\"\(String(repeating: "a", count: 33))\":1}",
])
func versionsOfAnotherFormAreRefused(json: String) throws {
  #expect(throws: RefusedAnswer.self) { try SavedVersions(json: json) }
  #expect(throws: Never.self) {
    try SavedVersions(json: "{\"\(String(repeating: "a", count: 32))\":1}")
  }
}
