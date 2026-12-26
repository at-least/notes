import Foundation
import NotesAPI
import NotesSyncTestSupport
import Testing

@testable import NotesCrypto
@testable import NotesSync

/// One word as two keyboards give it: "é" as one character, and as an "e" with an accent after it. Swift's `==` takes the
/// two for one text; a password, a path or a command that holds the one is not the one that holds the other.
private let composed = "caf\u{E9}"
private let decomposed = "cafe\u{301}"

private let key = NotesCrypto.makeMasterKey()
private let lockPassword: Password = "lock password 12"

/// Each place that asks whether two texts are the same asks for the same bytes.
@Suite(.temporaryFolder)
struct SameTextTests {
  private func met(_ note: StoredNote, by content: NoteContent) throws -> NoteWrite {
    try SyncDecisions.write(
      over: note,
      row: NoteRow(id: note.id, versions: saved(["e1": 3]), content: content, updatedAt: 55),
      key: key, timeZone: .gmt, newID: { "copy" })
  }

  private func note(_ id: String, _ text: String, sent: [SentHash] = []) throws -> StoredNote {
    StoredNote(
      id: id, body: .living(.text(text)), updatedAt: 100, base: try saved(["e1": 2]),
      waiting: .edited,
      sent: sent, typedCopy: nil, revision: 7)
  }

  /// A store with one note, as a pull left it with `text`.
  private func storePulled(_ text: String) async throws -> (store: LocalStore, id: String) {
    let store = try await openStore(at: tempStoreURL("same-text"))
    let id = testID()
    try await store.writePullPage(naming: [], resume: 1, epoch: "e1", walk: nil) { _ in
      [.insert(id: id, .text(text), base: try saved(["e1": 3]), editedAt: 1)]
    }
    return (store, id)
  }

  private func copies(in store: LocalStore, besides id: String) async throws -> [[UInt8]] {
    try await store.notes().filter { $0.id != id }.compactMap(\.text).compactMap { text in
      text.range(of: "\n\n").map { Array(text[$0.upperBound...].utf8) }
    }
  }

  @Test func aTextThatMeetsItselfSpelledInOtherBytesIsAnotherTextToASync() throws {
    let id = testID()
    let write = try met(
      note(id, decomposed), by: .live(try NotesCrypto.encryptNote(composed, id: id, key: key)))
    guard case .change(_, .keep, let copy?) = write else {
      throw DidNot("the note was to stay with the row's text in a copy, and the sync made \(write)")
    }
    #expect(
      copy.content.text?.utf8.elementsEqual("\(copyLine(decomposed))\(composed)".utf8) == true)
  }

  private func copyLine(_ title: String) -> String {
    "Conflicted copy of “\(title)”, 1970-01-01 00:00\n\n"
  }

  @Test func aNoteTypedAgainInOtherBytesOverItsOwnLostSaveGoesOnWaiting() throws {
    let id = testID()
    let blob = try NotesCrypto.encryptNote(composed, id: id, key: key)
    let write = try met(note(id, decomposed, sent: [SentHash(of: blob)]), by: .live(blob))
    guard case .change(_, .ownSave, nil) = write else {
      throw DidNot("the note was to go on waiting with what was typed, and the sync made \(write)")
    }
  }

  @Test func anEditTypedOverTheRowsTextInOtherBytesKeepsTheRowsInACopy() async throws {
    let (store, id) = try await storePulled(composed)
    let answer = try await store.writeEdit(
      id: id, .plain("typed"), typedOver: .text(decomposed), bringsBack: false, now: 9,
      timeZone: .gmt)
    #expect(!answer.isInPlace)
    #expect(try await copies(in: store, besides: id) == [Array(composed.utf8)])
  }

  @Test func anEditThatLeavesTheRowsTextInOtherBytesKeepsTheRowsInACopy() async throws {
    let (store, id) = try await storePulled(composed)
    let answer = try await store.writeEdit(
      id: id, .plain(decomposed), typedOver: .text("cafe"), bringsBack: false, now: 9,
      timeZone: .gmt)
    #expect(!answer.isInPlace)
    #expect(
      try await store.note(id: id)?.text?.utf8.elementsEqual(decomposed.utf8) == true)
    #expect(try await copies(in: store, besides: id) == [Array(composed.utf8)])
  }

  @Test func anUndoOverTheSameTextInOtherBytesKeepsWhatTheDeleteTookInACopy() async throws {
    let (store, id) = try await storePulled(composed)
    let deleted = try #require(try await deleteNote(store, id, now: 5))
    let row = try #require(try await store.storedNote(id: id))
    try await store.writePullPage(naming: [], resume: 2, epoch: "e1", walk: nil) { _ in
      [
        .change(
          read: row, .take(.text(decomposed), on: try saved(["e1": 4]), editedAt: 6), copy: nil)
      ]
    }
    let answer = try await store.restore(deleted, timeZone: .gmt)
    #expect(answer != .isThereAlready)
    #expect(try await copies(in: store, besides: id) == [Array(composed.utf8)])
  }

  @Test func aDeleteOfATextShownInOtherBytesLeavesTheNote() async throws {
    let (store, id) = try await storePulled(composed)
    let answer = try await store.deleteNote(id: id, shown: .text(decomposed), now: 5)
    guard case .changed = answer else { throw DidNot("the delete ended \(answer)") }
  }

  /// A note that another device locked, and the copy of what was typed over the lock, which held "text" before.
  private func typedOverALock(_ text: String, in zone: TimeZone = .gmt) async throws -> (
    store: LocalStore, id: String, copy: String
  ) {
    let store = try await openStore(at: tempStoreURL("typed-over-a-lock"))
    let id = testID()
    try await store.createNote(id: id, text: "secret", now: 1)
    let blob = try makeLockedNote("secret", password: lockPassword).blob
    try await lockNote(store, id, blob: blob, now: 1_700_000_000_000)
    return (store, id, try await type(text, over: "secret", into: id, of: store, in: zone))
  }

  private func type(
    _ text: String, over held: String, into id: String, of store: LocalStore,
    in zone: TimeZone = .gmt
  ) async throws -> String {
    let answer = try await store.writeEdit(
      id: id, .plain(text), typedOver: .text(held), bringsBack: true, now: 9, timeZone: zone)
    return try #require(answer.copy, "the edit over the lock ended \(answer)")
  }

  @Test func aCopyOfTypingThatWasSpelledAnewSinceStaysAndTheTypingGoesIntoAnother() async throws {
    let (store, id, first) = try await typedOverALock(decomposed)
    let held = try #require(try await store.note(id: first)?.text)
    let spelledAnew = held.precomposedStringWithCanonicalMapping
    try await editNote(store, first, to: spelledAnew, now: 10)

    let second = try await type(decomposed + "!", over: decomposed, into: id, of: store)
    #expect(second != first, "the typing went over a copy that held other bytes")
    #expect(
      try await store.note(id: first)?.text?.utf8.elementsEqual(spelledAnew.utf8) == true)
  }

  /// The line that heads the copy is dated in the zone the device was in as it was made.
  @Test func oneSpellOfTypingHasOneCopyAcrossTimeZonesAndTheCopyKeepsItsLine() async throws {
    let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
    let (store, id, first) = try await typedOverALock("typed", in: tokyo)

    let second = try await type("typed on", over: "typed", into: id, of: store, in: .gmt)
    #expect(second == first, "the zone's change made a second copy")
    #expect(
      try await store.note(id: first)?.text
        == "Conflicted copy of “typed”, 2023-11-15 07:13\n\ntyped on")
  }

  /// A title reads `&#10;` as the line break it stands for: written so into the line, it would end it early, and what
  /// stands under the line would be found by none.
  @Test func aTitleWithLineBreaksInItMakesOneLineOfItsCopy() async throws {
    let typed = "a&#10;&#10;b"
    let (store, id, first) = try await typedOverALock(typed)
    #expect(
      try await store.note(id: first)?.text
        == "Conflicted copy of “a b”, 2023-11-14 22:13\n\n\(typed)")
    #expect(try await type(typed + "c", over: typed, into: id, of: store) == first)
  }
}

extension Content {
  fileprivate var text: String? {
    guard case .text(let text) = self else { return nil }
    return text
  }
}
