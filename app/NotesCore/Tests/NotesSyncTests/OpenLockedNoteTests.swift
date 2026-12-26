import Foundation
import NotesAPI
import NotesCrypto
import NotesSyncTestSupport
import OneSQLite
import Testing

@testable import NotesSync

/// What is typed into an open locked note, against what a sync put into its row since it was opened.
@Suite(.temporaryFolder) struct OpenLockedNoteTests {
  private struct Opened {
    let path: URL
    let store: LocalStore
    let id: String
    let open: OpenLock

    /// A sync's write of the row, on `base`, dated 7.
    func pull(_ edit: (SavedVersions) -> Edit) async throws {
      let read = try #require(try await store.storedNote(id: id))
      try await store.writePullPage(
        writes: [.change(read: read, edit(OpenLockedNoteTests.base), copy: nil)], resume: 1,
        epoch: "e2", walk: nil)
    }

    func type(_ text: String, current: OpenLock?, bringsBack: Bool = true) async throws
      -> EditAnswer
    {
      try await store.writeEdit(
        id: id, .openLocked(text, under: open.key, open: current), typedOver: .locked(open.blob),
        bringsBack: bringsBack, now: 9, timeZone: .gmt)
    }

    func copies() async throws -> [StoredNote] {
      var copies: [StoredNote] = []
      for note in try await store.notes() where note.id != id {
        copies.append(try #require(try await store.storedNote(id: note.id)))
      }
      return copies
    }
  }

  private static var base: SavedVersions { get throws { try saved(["e2": 4]) } }

  private func locked(_ text: String, _ password: Password) throws -> OpenLock {
    let (blob, key) = try makeLockedNote(text, password: password)
    return OpenLock(blob: blob, key: key)
  }

  private func opened() async throws -> Opened {
    let path = try tempStoreURL("open-locked")
    let store = try await openStore(at: path)
    let id = testID()
    let open = try locked("secret", "pw")
    try await store.createNote(id: id, text: "secret", now: 1)
    try await lockNote(store, id, blob: open.blob, now: 2)
    return Opened(path: path, store: store, id: id, open: open)
  }

  private func text(_ blob: LockedNote?, _ password: Password) throws -> String {
    try NotesCrypto.unlockLockedNote(try #require(blob), password: password).text
  }

  /// The copy the session holds open as the edit has its turn.
  enum OpenCopy: CaseIterable {
    case theOneTypedOver, ofTheRowsBlob
    case ofABlobThatWasReplacedToo
  }

  @Test(arguments: OpenCopy.allCases)
  func anEditOverAnotherDevicesBlobLeavesThatOneInALockedCopy(_ copyHeld: OpenCopy) async throws {
    let opened = try await opened()
    let theirs = try locked("theirs", "changed")
    try await opened.pull { .take(.locked(theirs.blob), on: $0, editedAt: 7) }
    let current =
      switch copyHeld {
      case .theOneTypedOver: opened.open
      case .ofTheRowsBlob: theirs
      case .ofABlobThatWasReplacedToo: try locked("between", "changed before")
      }

    let answer = try await opened.type("typed", current: current)
    let row = try #require(try await opened.store.storedNote(id: opened.id))
    let isOfTheRow = copyHeld == .ofTheRowsBlob
    #expect(try text(row.blob, isOfTheRow ? "changed" : "pw") == "typed")
    #expect(try row.base == Self.base)
    #expect(row.isWaiting)
    let copies = try await opened.copies()
    let copy = try #require(copies.first)
    #expect(copies.count == 1)
    #expect(copy.blob == theirs.blob.asConflictCopy())
    #expect(copy.updatedAt == 7)
    #expect(copy.base == .none)
    #expect(copy.isWaiting)
    #expect(
      answer
        == .written(
          try #require(row.note), under: isOfTheRow ? theirs.key : opened.open.key,
          replacedIn: copy.id))
  }

  @Test func anEditOverATextThatAnotherDeviceUnlockedStaysLockedAndTheTextGoesIntoACopy()
    async throws
  {
    let opened = try await opened()
    try await opened.pull { .take(.text("theirs"), on: $0, editedAt: 7) }

    _ = try await opened.type("typed", current: opened.open)
    let row = try #require(try await opened.store.storedNote(id: opened.id))
    #expect(try text(row.blob, "pw") == "typed", "the text of a locked note is in a plain one")
    #expect(
      try await opened.copies().map(\.text) == [
        "Conflicted copy of “theirs”, 1970-01-01 00:00\n\ntheirs"
      ])
  }

  /// The lock that came stays, as nothing here could make it again, and one spell of typing has one copy, which stays locked.
  @Test func whatIsTypedOverALockOfAFormThisBuildDoesNotKnowGoesIntoOneLockedCopy() async throws {
    let opened = try await opened()
    let later = LockedNote(bytes: Data([0x05, 1, 2, 3]))
    try await opened.pull { .take(.locked(later), on: $0, editedAt: 7) }
    let row = try #require(try await opened.store.storedNote(id: opened.id))
    func type(_ text: String, over held: Content) async throws -> String {
      let answer = try await opened.store.writeEdit(
        id: opened.id, .openLocked(text, under: opened.open.key, open: opened.open),
        typedOver: held, bringsBack: true, now: 9, timeZone: .gmt)
      return try #require(answer.copy, "the edit over the lock ended \(answer)")
    }

    let copy = try await type("typed", over: .locked(opened.open.blob))
    #expect(try await type("typed on", over: .text("typed")) == copy)
    let stored = try #require(try await opened.store.storedNote(id: copy))
    #expect(try text(stored.blob, "pw") == "typed on")
    #expect(stored.blob?.isConflictCopy == true)
    #expect(stored.updatedAt == 7)
    #expect(stored.isWaiting)
    let after = try #require(try await opened.store.storedNote(id: opened.id))
    #expect(after.note == row.note, "the lock that came was written over")
    #expect(after.revision == row.revision)
    #expect(try await opened.copies().count == 1)

    let another = try await type("another spell", over: .text("typed"))
    #expect(another != copy, "the copy of another text was written over")
    #expect(try await opened.store.note(id: copy)?.blob == stored.blob)
  }

  @Test func anOpenLockedNoteEmptiedOverALockOfAFormThisBuildDoesNotKnowWritesNothing()
    async throws
  {
    let opened = try await opened()
    let later = LockedNote(bytes: Data([0x05, 1, 2, 3]))
    try await opened.pull { .take(.locked(later), on: $0, editedAt: 7) }
    #expect(try await opened.type("", current: opened.open) == .notWritten(.locked))
    #expect(try await opened.store.note(id: opened.id)?.blob == later)
    #expect(try await opened.copies() == [])
  }

  /// The push has made the copy, of the blob that was open, and the key typed next goes on in that one.
  @Test func whatIsTypedOnAfterAPushMetALockOfAFormThisBuildDoesNotKnowGoesIntoItsCopy()
    async throws
  {
    let opened = try await opened()
    let read = try #require(try await opened.store.storedNote(id: opened.id))
    let later = LockedNote(bytes: Data([0x05, 1, 2, 3]))
    let copy = ConflictCopy(
      id: testID(), content: .locked(opened.open.blob.asConflictCopy()), editedAt: 7,
      met: try Self.base)
    try #require(
      try await opened.store.writePushAnswer(
        .change(read: read, .take(.locked(later), on: Self.base, editedAt: 7), copy: copy)))

    #expect(try await opened.type("typed", current: opened.open) == .keptInCopy(id: copy.id))
    #expect(try text(try await opened.store.note(id: copy.id)?.blob, "pw") == "typed")
    #expect(try await opened.copies().count == 1)
  }

  @Test(arguments: [false, true])
  func anEditOverARowAnotherDeviceDeletedIsWrittenAgainAndOneDeletedHereIsNot(
    bringsBack: Bool
  ) async throws {
    let opened = try await opened()
    try await opened.pull { _ in .remove }

    let answer = try await opened.type("typed", current: nil, bringsBack: bringsBack)
    let row = try await opened.store.storedNote(id: opened.id)
    guard bringsBack else {
      #expect(answer == .notWritten(.gone))
      #expect(row == nil)
      return
    }
    #expect(answer.isBroughtBack)
    #expect(try text(row?.blob, "pw") == "typed")
    #expect(row?.base == SavedVersions.none)
    #expect(row?.isWaiting == true)
    #expect(try await opened.copies() == [])
  }

  @Test func aCopyTheStoreRefusesLeavesTheOtherDevicesBlobInItsRow() async throws {
    let opened = try await opened()
    let theirs = try locked("theirs", "pw")
    try await opened.pull { .take(.locked(theirs.blob), on: $0, editedAt: 7) }
    try await withFile(opened.path, file: .mustExist) { db in
      try await db.write { tx in
        try tx.execute(
          "CREATE TRIGGER refuse BEFORE INSERT ON notes BEGIN SELECT RAISE(ABORT, 'refused'); END")
      }
    }

    let refusal = await #expect(throws: SQLiteError.self) {
      _ = try await opened.type("typed", current: opened.open)
    }
    #expect(refusal?.wordsOfTheConstraint == "refused")
    #expect(try await opened.store.note(id: opened.id)?.blob == theirs.blob)
  }

  @Test func bothTextsReachBothDevicesWhereASyncBroughtOneUnderTheOther() async throws {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let phone = try await Device(fake: fake, key: key)
    let mac = try await Device(fake: fake, key: key)
    let id = try await phone.writeLocked("secret", under: "pw", at: 1)
    for device in [phone, mac] { try #require(await device.sync.syncNow() == .idle) }
    let held = try #require(try await mac.store.note(id: id)?.blob)
    let open = OpenLock(
      blob: held, key: try NotesCrypto.unlockLockedNote(held, password: "pw").key)
    try await phone.editLocked(id, to: "secret, phone", under: "pw", at: 2)
    for device in [phone, mac] { try #require(await device.sync.syncNow() == .idle) }

    _ = try await mac.store.writeEdit(
      id: id, .openLocked("secret, mac", under: open.key, open: open), typedOver: .locked(held),
      bringsBack: true, now: 4, timeZone: .gmt)
    for device in [mac, phone] { try #require(await device.sync.syncNow() == .idle) }
    for device in [mac, phone] {
      #expect(
        try await device.texts(lockedUnder: "pw")
          == ["locked copy: secret, phone", "locked: secret, mac"])
      #expect(try await device.store.notes().allSatisfy { !$0.isWaiting })
    }
  }
}

/// The copy that a push or a pull makes of what was typed here, as another device's lock takes its note.
@Suite(.temporaryFolder) struct TypedCopyTests {
  private func meetingALock() async throws -> (mac: Device, id: String) {
    let key = NotesCrypto.makeMasterKey()
    let fake = FakeNotesAPI()
    await fake.setKeyring(try makeKeyringData(key: key))
    let phone = try await Device(fake: fake, key: key)
    let mac = try await Device(fake: fake, key: key)
    let id = try await phone.write("A", at: 1)
    for device in [phone, mac] { try #require(await device.sync.syncNow() == .idle) }
    try await phone.lock(id, under: "pw", at: 2)
    try #require(await phone.sync.syncNow() == .idle)
    try await mac.edit(id, to: "Ax", at: 3)
    try #require(await mac.sync.syncNow() == .idle)
    try #require(try await mac.texts(lockedUnder: "pw") == ["copy: Ax", "locked: A"])
    return (mac, id)
  }

  @Test func whatIsTypedOnAfterAPushMadeTheCopyGoesIntoThatOne() async throws {
    let (mac, id) = try await meetingALock()
    let answer = try await mac.store.writeEdit(
      id: id, .plain("Axy"), typedOver: .text("Ax"), bringsBack: true, now: 4, timeZone: .gmt)
    #expect(answer.copy != nil, "the edit ended \(answer)")
    #expect(try await mac.texts(lockedUnder: "pw") == ["copy: Axy", "locked: A"])
  }

  @Test func theSealOfTheNoteSealsTheCopyAPushMadeAndTheNextOneNothing() async throws {
    let (mac, id) = try await meetingALock()
    try await mac.lock(id, under: "pw", at: 4)
    let texts = try await mac.texts(lockedUnder: "pw")
    #expect(texts.count == 2)
    #expect(texts.contains("locked: A"))
    #expect(texts.contains { $0.hasPrefix("locked: Conflicted copy of “Ax”") })
    let blob = try makeLockedNote("again", password: "pw").blob
    let answer = try await mac.store.sealPlainNote(id: id, now: 5) { _ in blob }
    #expect(answer == .nothingToSeal(locked: try await mac.store.note(id: id)))
  }
}
