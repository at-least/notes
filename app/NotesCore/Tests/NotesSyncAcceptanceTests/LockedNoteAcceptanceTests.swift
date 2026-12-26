import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

/// Locked notes on two devices: what is typed on both stays on both, locked, and a blob that was not sealed for its note
/// is neither shown nor written.
@Suite(.temporaryFolder)
struct LockedNoteAcceptanceTests {
  private let key = NotesCrypto.makeMasterKey()
  private let fake = FakeNotesAPI()
  private let password: Password = "lock password 12"
  private let changed: Password = "changed password 34"

  private func devices() async throws -> (phone: Device, mac: Device) {
    await fake.setKeyring(try makeKeyringData(key: key))
    return (try await Device(fake: fake, key: key), try await Device(fake: fake, key: key))
  }

  private func syncInTurns(_ devices: Device...) async throws {
    for device in devices + devices { try await device.syncToIdle() }
  }

  /// A note locked on the phone and typed in on both devices, the phone's edit on the server first: the copy holds it.
  private func typedInOnBoth() async throws -> (phone: Device, mac: Device, id: String) {
    let (phone, mac) = try await devices()
    let id = try await phone.writeLocked("secret", under: password, at: 1)
    try await syncInTurns(phone, mac)
    try await phone.editLocked(id, to: "the phone's", under: password, at: 2)
    try await mac.editLocked(id, to: "the Mac's", under: password, at: 3)
    try await syncInTurns(phone, mac)
    return (phone, mac, id)
  }

  private func copysID(on device: Device) async throws -> String {
    let copies = try await device.store.notes().filter { $0.blob?.isConflictCopy == true }
    try #require(copies.count == 1, "\(copies.count) locked conflict copies stand here")
    return copies[0].id
  }

  @Test func bothTextsOfALockedNoteTypedInOnTwoDevicesStayLockedOnBoth() async throws {
    let (phone, mac, id) = try await typedInOnBoth()
    for device in [phone, mac] {
      #expect(
        try await device.texts(lockedUnder: password)
          == ["locked copy: the phone's", "locked: the Mac's"])
      #expect(try await device.store.notes().allSatisfy { !$0.isWaiting })
    }
    #expect(try await mac.store.note(id: id)?.updatedAt == 3)
    let copy = try #require(try await mac.store.note(id: copysID(on: mac)))
    #expect(copy.updatedAt >= FakeNotesAPI.clockStart, "the copy is not dated by the server's row")
  }

  @Test func aLockedCopyIsTypedInAndOpenedOnTheOtherDevice() async throws {
    let (phone, mac, _) = try await typedInOnBoth()
    try await mac.editLocked(
      copysID(on: mac), to: "the phone's, typed on", under: password, at: 10)
    try await syncInTurns(mac, phone)
    for device in [phone, mac] {
      #expect(
        try await device.texts(lockedUnder: password)
          == ["locked copy: the phone's, typed on", "locked: the Mac's"])
    }
  }

  @Test func aLockedCopyMovesToAChangedPasswordAndIsTypedInAfter() async throws {
    let (phone, mac, _) = try await typedInOnBoth()
    try await mac.changePassword(from: password, to: changed)
    try await syncInTurns(mac, phone)
    #expect(
      try await phone.texts(lockedUnder: changed)
        == ["locked copy: the phone's", "locked: the Mac's"])

    try await phone.editLocked(
      copysID(on: phone), to: "after the change", under: changed, at: 10)
    try await syncInTurns(phone, mac)
    for device in [phone, mac] {
      #expect(
        try await device.texts(lockedUnder: changed)
          == ["locked copy: after the change", "locked: the Mac's"])
    }
  }

  @Test func aLockedCopyTypedInOnTwoDevicesHasACopyOfItsOwn() async throws {
    let (phone, mac, _) = try await typedInOnBoth()
    let copy = try await copysID(on: phone)
    try await phone.editLocked(copy, to: "copy, the phone's", under: password, at: 10)
    try await mac.editLocked(copy, to: "copy, the Mac's", under: password, at: 11)
    try await syncInTurns(phone, mac)
    for device in [phone, mac] {
      #expect(
        try await device.texts(lockedUnder: password) == [
          "locked copy: copy, the Mac's", "locked copy: copy, the phone's", "locked: the Mac's",
        ])
    }
  }

  /// The cost that PLAN.md states: the edit was made from the text that was sealed anew, and nothing says so.
  @Test func aPasswordChangeMeetingAnEditOfTheSameTextLeavesTheOldPasswordsNoteAndTheNewOnesCopy()
    async throws
  {
    let (phone, mac) = try await devices()
    let id = try await phone.writeLocked("secret", under: password, at: 1)
    try await syncInTurns(phone, mac)
    try await phone.changePassword(from: password, to: changed)
    try await mac.editLocked(id, to: "secret, edited", under: password, at: 2)
    try await syncInTurns(phone, mac)
    for device in [phone, mac] {
      let notes = try await device.store.notes()
      let locked = try #require(notes.first { $0.id == id }?.blob)
      let copy = try #require(notes.first { $0.id != id }?.blob)
      #expect(notes.count == 2)
      #expect(
        try NotesCrypto.unlockLockedNote(locked, password: password).text == "secret, edited")
      #expect(copy.isConflictCopy)
      #expect(try NotesCrypto.unlockLockedNote(copy, password: changed).text == "secret")
    }
  }

  /// What a server that is not to be trusted could answer with.
  enum Forged: CaseIterable {
    case blobOfAnotherNote, lockGivenAsAText, textGivenAsALock
  }

  @Test(arguments: Forged.allCases, [true, false])
  func aBlobThatWasNotSealedForItsNoteEndsTheSyncAndIsNeitherShownNorWritten(
    forged: Forged, meetsAnEdit: Bool
  ) async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.writeLocked("secret", under: password, at: 1)
    let other = try await phone.writeLocked("another secret", under: password, at: 2)
    try await syncInTurns(phone, mac)
    if meetsAnEdit { try await mac.editLocked(id, to: "typed here", under: password, at: 3) }
    let before = try await mac.store.notes()

    let lock = try #require(await fake.row(id: id)?.blob)
    let blob: Data
    switch forged {
    case .blobOfAnotherNote: blob = try #require(await fake.row(id: other)?.blob)
    case .lockGivenAsAText: blob = Data([0x01]) + lock.dropFirst()
    case .textGivenAsALock:
      blob = Data([0x02]) + (try NotesCrypto.encryptNote("text", id: id, key: key)).dropFirst()
    }
    await fake.saveElsewhere(id: id, blob: blob)

    #expect(
      await mac.sync.syncNow()
        == .failed(
          "A note last edited 2 days ago couldn't be decrypted. Notes can't sync until it is repaired. What you write stays on this device."
        ))
    #expect(try await mac.store.notes() == before)
    #expect(await fake.row(id: id)?.blob == blob, "the device wrote over what it could not open")
  }

  @Test func aRefusedPutWhoseRowIsAnotherNotesEndsTheSyncAndWritesNothing() async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.writeLocked("secret", under: password, at: 1)
    let other = try await phone.writeLocked("another secret", under: password, at: 2)
    try await syncInTurns(phone, mac)
    try await phone.editLocked(id, to: "the phone's", under: password, at: 3)
    #expect(await phone.sync.syncNow() == .idle)
    try await mac.editLocked(id, to: "typed here", under: password, at: 4)
    let before = try await mac.store.notes()

    let sync = Sync(
      store: mac.store, api: AnswersWithAnotherNote(fake, answering: other),
      locale: Locale(identifier: "en_US"), calendar: Calendar(identifier: .gregorian),
      now: { testNow }, masterKey: { [key] in key })
    #expect(
      await sync.syncNow()
        == .retrying("Notes couldn't sync. The server had a problem. Notes will try again."))
    #expect(try await mac.store.notes() == before)
  }
}

/// A server whose refusal of a put names another note than the one that was put.
private struct AnswersWithAnotherNote: NotesAPI {
  private let server: FakeNotesAPI
  private let other: String

  init(_ server: FakeNotesAPI, answering other: String) {
    (self.server, self.other) = (server, other)
  }

  func changes(since: Int) async throws -> ChangesResponse {
    try await server.changes(since: since)
  }

  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    let outcome = try await server.putNote(
      id: id, base: base, sameAsBase: sameAsBase, content: content, epoch: epoch)
    guard case .conflict = outcome else { return outcome }
    return try await server.putNote(
      id: other, base: .none, sameAsBase: false, content: content, epoch: epoch)
  }

  func keyring() async throws -> KeyringRead { try await server.keyring() }

  func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
    -> PutKeyringOutcome
  {
    try await server.putKeyring(baseVersion: baseVersion, blob: blob, epoch: epoch)
  }
}
