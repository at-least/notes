import Foundation
import NotesCrypto
import NotesSync
import Testing

@testable import Notes_iOS

/// What the app holds of a password, a key or a note's text shows nothing of it, however it is put into words. NotesCore's
/// own types are in the tests of this name there.
@MainActor
@Suite
struct NotShownTests {
  private static let password = Password(NeverShown.text)

  private func locked() throws -> LockedNote {
    try LockedNote(bytes: Data([0x03]) + NeverShown.bytes)
  }

  @Test
  func theEndsAndTheFormsThatCarryAPasswordShowNothingOfIt() {
    #expect(NeverShown.shown(of: OpenEnd.refused(adopting: Self.password)) == [])
    #expect(NeverShown.shown(of: ChangeEnd.recordTook(new: Self.password)) == [])
    for edit in [
      PasswordEdit.set(Self.password), .adopt(Self.password), .stale(Self.password),
    ] {
      #expect(NeverShown.shown(of: edit) == [])
    }
    #expect(NeverShown.shown(of: KeyPassword.typed(Self.password)) == [])
    #expect(NeverShown.shown(of: KeyPassword.session(Self.password)) == [])
    #expect(
      NeverShown.shown(of: KeptCommit(current: Self.password, new: Self.password, notes: [])) == [])
  }

  @Test
  func theSessionShowsNothingOfWhatItHolds() {
    var session = Session()
    session.password = Self.password
    session.search = NeverShown.text
    #expect(NeverShown.shown(of: session) == [])
  }

  @Test
  func whatTheEditorHoldsShowsNothing() throws {
    let key = try NotesCrypto.makeLockedNoteKey(password: Self.password)
    let lock = OpenLock(blob: try locked(), key: key)
    #expect(
      NeverShown.shown(of: OpenCopy(lock: lock, text: NeverShown.text, run: EditRun(over: lock)))
        == [])
    #expect(
      NeverShown.shown(of: Typing(text: NeverShown.text, run: EditRun(over: NeverShown.text))) == []
    )
    #expect(NeverShown.shown(of: EditedNote.openLocked(EditRun(over: NeverShown.text))) == [])
    #expect(NeverShown.shown(of: Detail.plain(text: NeverShown.text)) == [])
    #expect(NeverShown.shown(of: Detail.copy(text: NeverShown.text)) == [])
  }

  @Test
  func whatATestScriptsOfTheFakeServerShowsNothing() {
    let lock = FakeServerAPI.State.Lock(bytes: NeverShown.bytes, updatedAt: 1)
    #expect(NeverShown.shown(of: lock) == [])
    var state = FakeServerAPI.State()
    state.edits = ["a": NeverShown.text]
    state.locks = ["a": lock]
    #expect(NeverShown.shown(of: state) == [])
  }

  /// A digest tells whether a text that somebody guesses is the one.
  @Test
  func whatTheScreenShowedOfANoteShowsNothing() throws {
    let digest = ContentDigest.digest(of: NeverShown.text)
    let hex = digest.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    #expect(everyShowing(of: digest).contains { $0.contains(hex) })
    #expect(NeverShown.shown(of: ContentDigest(.text(NeverShown.text)), or: [hex]) == [])
    #expect(NeverShown.shown(of: Shown(.text(NeverShown.text)), or: [hex]) == [])
    #expect(
      NeverShown.shown(of: Shown(.locked(try locked()), reading: NeverShown.text), or: [hex]) == [])
  }

  @Test
  func theLinesOfTheListAndTheMarkdownShowNothing() {
    let now = 1_700_000_000_000
    #expect(
      NeverShown.shown(
        of: Decisions.rowLines(
          of: .text(NeverShown.text), updatedAt: now, now: now, locale: .init(identifier: "en"),
          calendar: .init(identifier: .gregorian))) == [])
    #expect(
      NeverShown.shown(
        of: AttentionLine.sync("Couldn’t sync “\(NeverShown.text)”.", needsAction: true)) == [])
    #expect(
      NeverShown.shown(
        of: Markdown.apply(.bold, text: NeverShown.text, selection: NSRange(location: 0, length: 0))
      ) == [])
    #expect(NeverShown.shown(of: Markdown.render(line: NeverShown.text)) == [])
  }

  /// A failed comparison would else say the same words of both its sides.
  @Test
  func whatATestThatFailsSaysOfTwoValuesTellsThemApart() {
    func areToldApart<Value>(_ one: Value, _ other: Value) -> Bool {
      String(describingForTest: one) != String(describingForTest: other)
    }
    let (one, other) = (Password("one"), Password("other"))
    #expect(areToldApart(one, other))
    #expect(areToldApart(PasswordEdit.set(one), .set(other)))
    #expect(areToldApart(PasswordEdit.adopt(one), .adopt(other)))
    #expect(areToldApart(PasswordEdit.stale(one), .stale(other)))
    #expect(areToldApart(PasswordEdit.set(one), .adopt(one)))
    #expect(areToldApart(OpenEnd.refused(adopting: one), .refused(adopting: other)))
    #expect(areToldApart(OpenEnd.refused(adopting: one), .refused(adopting: nil)))
    #expect(areToldApart(OpenEnd.unconfirmed(.noConnection), .unconfirmed(.otherForm)))
    func lines(_ title: String, _ preview: String?) -> Decisions.RowLines {
      .init(title: title, isLocked: false, date: "now", preview: preview)
    }
    #expect(areToldApart(lines("one", nil), lines("other", nil)))
    #expect(areToldApart(lines("one", "a"), lines("one", "b")))
  }
}
