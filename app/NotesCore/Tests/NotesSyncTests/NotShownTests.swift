import CryptoKit
import Foundation
import NotesSyncTestSupport
import Testing

@testable import NotesAPI
@testable import NotesCrypto
@testable import NotesSync

/// What holds a password, a key or a text shows nothing of it, however it is put into words.
@Suite struct NotShownTests {
  private static let key = LockedNoteKey(
    form: .note, symmetricKey: SymmetricKey(data: NeverShown.bytes), header: NeverShown.bytes)

  private func locked() -> LockedNote {
    LockedNote(bytes: Data([0x03]) + NeverShown.bytes)
  }

  private func note(_ content: Content) -> Note {
    Note(id: "a", content: content, updatedAt: 1, isWaiting: false)
  }

  /// Without it a spelling that nothing ever shows would hold every test here.
  @Test func whatIsLookedForIsWhatAValueWithoutTheProtectionShows() {
    #expect(NeverShown.shown(of: NeverShown.text).count == everyShowing(of: "").count)
    let bytes = everyShowing(of: NeverShown.bytes)
    #expect(bytes.contains { $0.contains("235") })
    // Swift writes where a private type was loaded, "(unknown context at $1023…)", and those digits can be a spelling too
    #expect(everyShowing(of: "").allSatisfy { !$0.contains("unknown context") })
  }

  @Test func aPasswordShowsNothing() {
    #expect(NeverShown.shown(of: Password(NeverShown.text)) == [])
    #expect("\(Password(NeverShown.text))" == "Password, not shown")
  }

  @Test func aLockedNotesKeyShowsNothing() {
    #expect(NeverShown.shown(of: Self.key) == [])
  }

  /// CryptoKit's own type, which the session and the sync hold the master key in.
  @Test func theMasterKeyShowsNothing() {
    #expect(NeverShown.shown(of: SymmetricKey(data: NeverShown.bytes)) == [])
  }

  @Test func aLockedNoteShowsNothing() throws {
    #expect(NeverShown.shown(of: locked()) == [])
    #expect(NeverShown.shown(of: OpenLock(blob: locked(), key: Self.key)) == [])
  }

  @Test func theRecordShowsNothing() {
    #expect(
      NeverShown.shown(
        of: KeyringBlob(
          format: 1, keyID: NeverShown.text, kdf: NeverShown.text, iterations: 1,
          salt: NeverShown.bytes,
          sealed: NeverShown.bytes)) == [])
    #expect(NeverShown.shown(of: KeyringResponse(version: 1, blob: NeverShown.bytes)) == [])
  }

  @Test func aBlobOnItsWayShowsNothing() {
    let content = NoteContent.live(NeverShown.bytes)
    #expect(NeverShown.shown(of: content) == [])
    #expect(
      NeverShown.shown(of: NoteRow(id: "a", versions: .none, content: content, updatedAt: 1)) == [])
    #expect(
      NeverShown.shown(
        of: PutNoteBody(base: .none, isSameAsBase: false, content: content, epoch: "e1")) == [])
    #expect(
      NeverShown.shown(of: PutKeyringBody(baseVersion: 0, blob: NeverShown.bytes, epoch: "e1"))
        == [])
  }

  @Test(arguments: [true, false])
  func aNotesContentShowsNothing(isLocked: Bool) throws {
    let content: Content = isLocked ? .locked(locked()) : .text(NeverShown.text)
    #expect(NeverShown.shown(of: content) == [])
    #expect(NeverShown.shown(of: note(content)) == [])
    #expect(
      NeverShown.shown(
        of: StoredNote(
          id: "a", body: .living(content), updatedAt: 1, base: .none, waiting: .edited,
          sent: [], typedCopy: nil, revision: 1)) == [])
    let deleted = DeletedNote(
      id: "a", content: content, updatedAt: 1, base: .none, sent: [], typedCopy: nil)
    #expect(NeverShown.shown(of: deleted) == [])
    #expect(NeverShown.shown(of: DeleteAnswer.deleted(deleted)) == [])
    #expect(NeverShown.shown(of: DeleteAnswer.changed(note(content))) == [])
    #expect(
      NeverShown.shown(of: EditAnswer.written(note(content), under: Self.key, replacedIn: nil))
        == [])
    #expect(
      NeverShown.shown(
        of: ConflictCopy(id: "a", content: content, editedAt: 1, met: .none)) == [])
  }

  @Test func whatIsTypedAndWhatASealSealedShowNothing() throws {
    #expect(NeverShown.shown(of: TypedText.plain(NeverShown.text)) == [])
    #expect(
      NeverShown.shown(of: TypedText.openLocked(NeverShown.text, under: Self.key, open: nil)) == [])
    #expect(
      NeverShown.shown(
        of: PlainNoteSeal.sealed(note(.text(NeverShown.text)), text: NeverShown.text, beside: nil))
        == [])
  }

  @Test func aLineOfMarkdownAndARefusedNotesTitleShowNothing() {
    #expect(NeverShown.shown(of: InlineMarkdown.parse(line: "# \(NeverShown.text)")) == [])
    #expect(NeverShown.shown(of: RefusedNote.titled(NeverShown.text)) == [])
    #expect(NeverShown.shown(of: SyncStatus.failed("Couldn’t sync “\(NeverShown.text)”.")) == [])
    #expect(NeverShown.shown(of: SyncStatus.retrying("Couldn’t sync “\(NeverShown.text)”.")) == [])
  }

  /// A failed comparison would else say the same words of both its sides.
  @Test func whatATestThatFailsSaysOfTwoValuesTellsThemApart() {
    func areToldApart<Value>(_ one: Value, _ other: Value) -> Bool {
      String(describingForTest: one) != String(describingForTest: other)
    }
    #expect(areToldApart(Password("one"), Password("other")))
    let (one, other) = (Data([1]), Data([2]))
    #expect(
      areToldApart(
        KeyringResponse(version: 1, blob: one), KeyringResponse(version: 1, blob: other)))
    #expect(
      areToldApart(
        KeyringResponse(version: 1, blob: one), KeyringResponse(version: 2, blob: one)))
    #expect(areToldApart(NoteContent.live(one), .live(other)))
    #expect(areToldApart(NoteContent.live(one), .deleted))
    #expect(areToldApart(RefusedNote.titled("one"), .titled("other")))
    #expect(areToldApart(RefusedNote.titled("one"), .titled("one", lineGoesOn: true)))
    #expect(areToldApart(RefusedNote.locked(editedAt: 1), .locked(editedAt: 2)))
  }
}
