import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

/// The Undo of a delete, whatever two devices did in between: the text a delete took and the one that is there by then
/// both stay.
@Suite(.temporaryFolder)
struct UndoAcceptanceTests {
  private let key = NotesCrypto.makeMasterKey()
  private let fake = FakeNotesAPI()
  private let password: Password = "lock password 12"

  private func devices() async throws -> (phone: Device, mac: Device) {
    await fake.setKeyring(try makeKeyringData(key: key))
    return (try await Device(fake: fake, key: key), try await Device(fake: fake, key: key))
  }

  private func syncInTurns(_ devices: Device...) async throws {
    for device in devices + devices { try await device.syncToIdle() }
  }

  /// The phone's edit meets the Mac's delete and brings the note back, and a pull has it on the Mac before the Undo. With
  /// `phoneSawIt` false the Mac deleted a text that the phone's edit was not made from.
  @Test(arguments: [true, false], [true, false])
  func anUndoOfANoteThatCameBackWithAnotherTextKeepsBothTextsOnBothDevices(
    phoneSawIt: Bool, isTypedOn: Bool
  ) async throws {
    let (phone, mac) = try await devices()
    let id = try await mac.write("first", at: 1)
    try await syncInTurns(mac, phone)
    try await mac.edit(id, to: "deleted", at: 2)
    #expect(await mac.sync.syncNow() == .idle)
    if phoneSawIt { #expect(await phone.sync.syncNow() == .idle) }
    try await phone.edit(id, to: "the phone's", at: 3)
    let deleted = try await mac.delete(id, at: 4)
    try await syncInTurns(mac, phone)
    try #require(try await mac.texts().contains("the phone's"), "the pull did not bring the edit")
    if isTypedOn { try await mac.edit(id, to: "the phone's, typed on", at: 5) }

    try await mac.undo(deleted)
    try await syncInTurns(mac, phone)
    let living = isTypedOn ? "the phone's, typed on" : "the phone's"
    for device in [phone, mac] {
      #expect(try await device.texts() == ["copy: deleted", living])
      #expect(try await device.store.note(id: id)?.text == living)
    }
  }

  @Test(arguments: [true, false])
  func anUndoOfANoteWithAnUnsentEditBringsTheEditBackWithNoCopy(deleteWentUp: Bool) async throws {
    let (phone, mac) = try await devices()
    let id = try await mac.write("first", at: 1)
    try await syncInTurns(mac, phone)
    try await mac.edit(id, to: "typed", at: 2)
    let deleted = try await mac.delete(id, at: 3)
    if deleteWentUp { try await syncInTurns(mac, phone) }

    try await mac.undo(deleted)
    #expect(try await mac.store.note(id: id)?.updatedAt == 2)
    try await syncInTurns(mac, phone)
    for device in [phone, mac] {
      #expect(try await device.texts() == ["typed"])
    }
  }

  @Test func anUndoOfALockedNoteThatCameBackMakesALockedCopy() async throws {
    let (phone, mac) = try await devices()
    let id = try await mac.writeLocked("deleted", under: password, at: 1)
    try await syncInTurns(mac, phone)
    try await phone.editLocked(id, to: "the phone's", under: password, at: 2)
    let deleted = try await mac.delete(id, at: 3)
    try await syncInTurns(mac, phone)

    try await mac.undo(deleted)
    try await syncInTurns(mac, phone)
    for device in [phone, mac] {
      #expect(
        try await device.texts(lockedUnder: password)
          == ["locked copy: deleted", "locked: the phone's"])
    }
  }

  @Test func anUndoOfANoteThatIsThereWithTheSameTextMakesNoCopy() async throws {
    let (phone, mac) = try await devices()
    let id = try await mac.write("kept", at: 1)
    try await syncInTurns(mac, phone)
    try await phone.edit(id, to: "typed", at: 2)
    let deleted = try await mac.delete(id, at: 3)
    try await syncInTurns(mac, phone)
    try await phone.edit(id, to: "kept", at: 4)
    try await syncInTurns(phone, mac)

    try await mac.undo(deleted)
    try await syncInTurns(mac, phone)
    for device in [phone, mac] {
      #expect(try await device.texts() == ["kept"])
      #expect(try await device.store.notes().allSatisfy { !$0.isWaiting })
    }
  }
}
