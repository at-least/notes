import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

/// A delete takes the content that the screen showed as the person deleted it, and none that a sync brought since.
@Suite(.temporaryFolder)
struct DeleteAcceptanceTests {
  private let key = NotesCrypto.makeMasterKey()
  private let fake = FakeNotesAPI()

  private func devices() async throws -> (phone: Device, mac: Device) {
    await fake.setKeyring(try makeKeyringData(key: key))
    return (try await Device(fake: fake, key: key), try await Device(fake: fake, key: key))
  }

  private func syncInTurns(_ devices: Device...) async throws {
    for device in devices + devices { try await device.syncToIdle() }
  }

  /// The Mac's note, which its screen shows, and which the phone has changed since: the Mac's sync has brought the change.
  private func noteChangedOnThePhone(to text: String) async throws -> (
    id: String, shown: Content, phone: Device, mac: Device
  ) {
    let (phone, mac) = try await devices()
    let id = try await mac.write("shown", at: 1)
    try await syncInTurns(mac, phone)
    let shown = try #require(try await mac.store.note(id: id)).content
    try await phone.edit(id, to: text, at: 2)
    try await phone.syncToIdle()
    try await mac.syncToIdle()
    return (id, shown, phone, mac)
  }

  @Test func aNoteThatAnotherDeviceChangedSinceItWasShownIsNotDeleted() async throws {
    let (id, shown, phone, mac) = try await noteChangedOnThePhone(to: "the phone's")

    let answer = try await mac.store.deleteNote(id: id, shown: shown, now: 3)
    guard case .changed(let note) = answer else {
      Issue.record("the delete took a text that was never shown: \(answer)")
      return
    }
    #expect(note.text == "the phone's")
    try await syncInTurns(mac, phone)
    #expect(try await mac.texts() == ["the phone's"])
    #expect(try await phone.texts() == ["the phone's"])
  }

  @Test func aSecondDeleteTakesTheTextThatTheFirstOneLeft() async throws {
    let (id, shown, phone, mac) = try await noteChangedOnThePhone(to: "the phone's")
    guard case .changed(let left) = try await mac.store.deleteNote(id: id, shown: shown, now: 3)
    else { throw DidNot("the first delete did not leave the note") }

    let answer = try await mac.store.deleteNote(id: id, shown: left.content, now: 4)
    guard case .deleted = answer else {
      Issue.record("the second delete left the note: \(answer)")
      return
    }
    try await syncInTurns(mac, phone)
    #expect(try await mac.texts().isEmpty)
    #expect(try await phone.texts().isEmpty)
  }

  @Test func aChangeThatArrivesBetweenTwoDeletesKeepsTheNoteOnceMore() async throws {
    let (id, shown, phone, mac) = try await noteChangedOnThePhone(to: "the phone's")
    guard case .changed(let left) = try await mac.store.deleteNote(id: id, shown: shown, now: 3)
    else { throw DidNot("the first delete did not leave the note") }
    try await phone.edit(id, to: "the phone's, typed on", at: 4)
    try await syncInTurns(phone, mac)

    let answer = try await mac.store.deleteNote(id: id, shown: left.content, now: 5)
    guard case .changed(let note) = answer else {
      Issue.record("the second delete took a text that was never shown: \(answer)")
      return
    }
    #expect(note.text == "the phone's, typed on")
  }

  /// The phone's two edits leave the text as it was, on another version and with another edit time.
  @Test func aNoteThatOnlySyncedIsDeletedAtOnce() async throws {
    let (phone, mac) = try await devices()
    let id = try await mac.write("shown", at: 1)
    try await syncInTurns(mac, phone)
    let shown = try #require(try await mac.store.note(id: id))
    for text in ["for a while", "shown"] {
      try await phone.edit(id, to: text, at: 2)
      try await phone.syncToIdle()
    }
    try await mac.syncToIdle()
    try #require(
      try await mac.store.note(id: id)?.updatedAt != shown.updatedAt,
      "the sync brought no other edit time")

    let answer = try await mac.store.deleteNote(id: id, shown: shown.content, now: 3)
    guard case .deleted = answer else {
      Issue.record("a sync that changed no text kept the note: \(answer)")
      return
    }
    try await syncInTurns(mac, phone)
    #expect(try await phone.texts().isEmpty)
  }
}
