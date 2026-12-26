import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

/// Devices and a server that does not have their notes: an empty one, or another account's. Its epochs are none that a
/// device has met. The tests read texts alone: a device that waits loses nothing and asks for nothing, and one that is
/// moved there, by a key of that server's, sends up every note it has and takes what is there.
@Suite(.temporaryFolder)
struct OtherServerAcceptanceTests {
  private let key = NotesCrypto.makeMasterKey()
  private let otherKey = NotesCrypto.makeMasterKey()
  private let fake = FakeNotesAPI()
  private let password: Password = "lock password 12"

  /// Which of two devices is moved to the other server first.
  enum First: CaseIterable {
    case phone, mac
  }

  enum Other: CaseIterable {
    case empty, anotherAccounts
  }

  private func devices() async throws -> (phone: Device, mac: Device) {
    await fake.setKeyring(try makeKeyringData(key: key))
    return (try await Device(fake: fake, key: key), try await Device(fake: fake, key: key))
  }

  /// The device once its key is the other server's: its store is as it was.
  private func moved(_ device: Device) -> Device {
    let key = otherKey
    return Device(
      store: device.store,
      sync: Sync(
        store: device.store, api: fake, locale: .autoupdatingCurrent,
        calendar: .autoupdatingCurrent,
        now: { testNow }, masterKey: { key }))
  }

  /// The database of the server that the devices find in the place of theirs. Another account's holds the note "theirs".
  private func database(of other: Other) async throws -> ServerStandIn.Copy {
    let server = FakeNotesAPI()
    if other == .anotherAccounts {
      await server.setKeyring(try makeKeyringData(key: otherKey))
      let theirs = try await Device(fake: server, key: otherKey)
      // As many starts as no epoch of the devices' server has: the stand-in counts them
      for _ in 1...9 { await server.startAgain() }
      _ = try await theirs.write("theirs", at: 1)
      try await theirs.syncToIdle()
    }
    return await server.copy()
  }

  /// Puts the other server in the place of the devices', with a password where a device has set one.
  private func moveTheServer(to other: Other) async throws {
    await fake.restore(try await database(of: other))
    if other == .empty { await fake.setKeyring(try makeKeyringData(key: otherKey)) }
  }

  private static func theirs(_ other: Other) -> [String] {
    other == .empty ? [] : ["theirs"]
  }

  @Test(arguments: Other.allCases)
  func aDeviceMovedToAnotherServerSendsUpEveryNoteWhateverWaitedInIt(other: Other) async throws {
    await fake.setKeyring(try makeKeyringData(key: key))
    let phone = try await Device(fake: fake, key: key)
    _ = try await phone.write("plain", at: 1)
    let locked = try await phone.writeLocked("secret", under: password, at: 2)
    let edited = try await phone.write("edited 1", at: 3)
    let editedLocked = try await phone.writeLocked("edited secret 1", under: password, at: 4)
    let deleted = try await phone.write("deleted", at: 5)
    let undone = try await phone.write("undone", at: 6)
    let undoneUnsent = try await phone.write("undone unsent", at: 7)
    let unanswered = try await phone.write("unanswered 1", at: 8)
    let lost = try await phone.write("lost", at: 100)
    try await phone.syncToIdle()
    let deleteThatWentUp = try await phone.delete(undone, at: 9)
    try await phone.syncToIdle()

    // The server loses a note, and no push of it is answered: it stands as one the server lost
    await fake.restore(await fake.copy(without: lost))
    await fake.setPutError(id: lost, error: .serverError(500))
    #expect(await phone.sync.syncNow() != .idle)
    // Two puts that the server took and nobody heard of, an edit's and a new note's
    await fake.setLoseResponseAfterApply(true)
    try await phone.edit(unanswered, to: "unanswered 2", at: 10)
    await phone.sync.syncNow()
    let created = try await phone.write("created unanswered", at: 11)
    await phone.sync.syncNow()
    for id in [unanswered, created] {
      #expect(await fake.row(id: id) != nil)
      #expect(try await phone.store.note(id: id)?.isWaiting == true)
    }

    try await phone.edit(edited, to: "edited 2", at: 12)
    try await phone.editLocked(editedLocked, to: "edited secret 2", under: password, at: 13)
    try await phone.delete(deleted, at: 14)
    try await phone.undo(try await phone.delete(undoneUnsent, at: 15))
    try await phone.undo(deleteThatWentUp)
    _ = try await phone.write("never sent", at: 16)
    let blob = try #require(try await phone.store.note(id: locked)?.blob)

    await fake.setLoseResponseAfterApply(false)
    await fake.setPutError(id: lost, error: nil)
    try await moveTheServer(to: other)
    let movedPhone = moved(phone)
    try await movedPhone.syncToIdle()
    let another = try await Device(fake: fake, key: otherKey)
    try await another.syncToIdle()

    let texts =
      [
        "created unanswered", "edited 2", "locked: edited secret 2", "locked: secret", "lost",
        "never sent", "plain", "unanswered 2", "undone", "undone unsent",
      ] + Self.theirs(other)
    #expect(try await movedPhone.texts(lockedUnder: password) == texts.sorted())
    #expect(try await another.texts(lockedUnder: password) == texts.sorted())
    #expect(try await fake.lock(id: locked, key: otherKey) == blob)
    #expect(try await movedPhone.store.notes().filter(\.isWaiting) == [])
  }

  @Test(arguments: First.allCases, Other.allCases)
  func twoDevicesMovedOneAfterTheOtherHaveEveryTextOfBoth(first: First, other: Other) async throws {
    let (phone, mac) = try await devices()
    let onPhone = try await phone.write("phone 1", at: 1)
    let onMac = try await phone.write("mac 1", at: 2)
    let onBoth = try await phone.write("both 1", at: 3)
    let lockedOnBoth = try await phone.writeLocked("secret 1", under: password, at: 4)
    let newerOnMac = try await phone.write("newer 1", at: 5)
    for device in [phone, mac] { try await device.syncToIdle() }
    // The Mac's save went up, and the phone never heard of it
    try await mac.edit(newerOnMac, to: "newer 2", at: 6)
    try await mac.syncToIdle()
    try await phone.edit(onPhone, to: "phone 2", at: 7)
    try await mac.edit(onMac, to: "mac 2", at: 8)
    try await phone.edit(onBoth, to: "both, the phone's", at: 9)
    try await mac.edit(onBoth, to: "both, the Mac's", at: 10)
    try await phone.editLocked(lockedOnBoth, to: "secret, the phone's", under: password, at: 11)
    try await mac.editLocked(lockedOnBoth, to: "secret, the Mac's", under: password, at: 12)

    try await moveTheServer(to: other)
    let (one, two) = first == .phone ? (phone, mac) : (mac, phone)
    let earlier = moved(one)
    try await earlier.syncToIdle()
    #expect(
      await two.sync.syncNow() == .serverWithoutTheNotes(.anotherKeyring),
      "the device that is not moved synced all the same")
    try await earlier.edit(onPhone, to: "phone, typed since the move", at: 13)
    let later = moved(two)
    for device in [earlier, later, earlier, later] { try await device.syncToIdle() }

    // The one that meets the other's text on the server keeps its own in the note
    let (own, copied) = first == .phone ? ("Mac", "phone") : ("phone", "Mac")
    let phoneTexts =
      first == .phone
      ? ["phone, typed since the move"] : ["phone 2", "copy: phone, typed since the move"]
    let texts =
      phoneTexts + [
        "mac 2", "newer 2", "both, the \(own)'s", "copy: both, the \(copied)'s",
        "locked: secret, the \(own)'s", "locked copy: secret, the \(copied)'s",
      ] + Self.theirs(other)
    #expect(try await earlier.texts(lockedUnder: password) == texts.sorted())
    #expect(try await later.texts(lockedUnder: password) == texts.sorted())
  }

  @Test(arguments: Other.allCases)
  func devicesWhoseServerWasAnotherOneForAWhileLoseNothingAndGoOnUnderTheirKey(other: Other)
    async throws
  {
    let (phone, mac) = try await devices()
    let onPhone = try await phone.write("phone 1", at: 1)
    let onMac = try await phone.write("mac 1", at: 2)
    _ = try await phone.writeLocked("secret", under: password, at: 3)
    for device in [phone, mac] { try await device.syncToIdle() }
    let own = await fake.copy()

    await fake.restore(try await database(of: other))
    let puts = await fake.putCalls()
    let pulls = await fake.changeCalls()
    for turn in 2...3 {
      try await phone.edit(onPhone, to: "phone \(turn)", at: turn * 10)
      try await mac.edit(onMac, to: "mac \(turn)", at: turn * 10)
      for device in [phone, mac] {
        #expect(
          await device.sync.syncNow()
            == .serverWithoutTheNotes(other == .empty ? .noKeyring : .anotherKeyring))
      }
    }
    #expect(await fake.putCalls() == puts)
    #expect(await fake.changeCalls() == pulls)

    await fake.restore(own)
    for device in [phone, mac, phone] { try await device.syncToIdle() }
    for device in [phone, mac] {
      #expect(
        try await device.texts(lockedUnder: password) == ["locked: secret", "mac 3", "phone 3"])
    }
  }
}
