import CryptoKit
import Foundation
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

/// Two devices and a server whose database goes back in time. The tests read texts alone: whatever names a version,
/// every text a person wrote is on both devices once both have synced, and a copy is made only of a text that the
/// note's own was not made from.
@Suite(.temporaryFolder)
struct RestoredServerAcceptanceTests {
  private let key = NotesCrypto.makeMasterKey()
  private let fake = FakeNotesAPI()
  private let password: Password = "lock password 12"

  /// Which device syncs first once the server is back.
  enum First: CaseIterable {
    case phone, mac
  }

  private func devices() async throws -> (phone: Device, mac: Device) {
    await fake.setKeyring(try makeKeyringData(key: key))
    return (try await Device(fake: fake, key: key), try await Device(fake: fake, key: key))
  }

  /// The device's pushes land, and it does not hear of what the other one saved.
  private func pushAlone(_ device: Device) async {
    await fake.setPullsDown(true)
    await device.sync.syncNow()
    await fake.setPullsDown(false)
  }

  /// The empty server is given its keyring again, by a device's setup: without one no sync goes past its first request.
  private func emptyTheServer() async throws {
    await fake.empty()
    await fake.setKeyring(try makeKeyringData(key: key))
  }

  private func syncInTurns(_ devices: (phone: Device, mac: Device), first: First) async throws {
    let order = first == .phone ? [devices.phone, devices.mac] : [devices.mac, devices.phone]
    for device in order + order + order {
      try await device.syncToIdle()
    }
  }

  /// The devices whose texts are not `texts`, with what they hold.
  private func devicesWithout(_ texts: [String], _ devices: (phone: Device, mac: Device))
    async throws -> [String]
  {
    let held = [
      ("the phone", try await devices.phone.texts(lockedUnder: password)),
      ("the Mac", try await devices.mac.texts(lockedUnder: password)),
    ]
    return held.filter { $0.1 != texts.sorted() }.map { "\($0) holds \($1)" }
  }

  /// Takes the notes the phone wrote first to three more saves, the Mac's store to the last but one of them.
  private func saveApart(
    _ phone: Device, _ mac: Device, _ edit: (_ text: String, _ now: Int) async throws -> Void
  ) async throws {
    for (now, text) in [(11, "second"), (12, "third")] {
      try await edit(text, now)
      await phone.sync.syncNow()
    }
    await mac.sync.syncNow()
    try await edit("fourth", 13)
    await pushAlone(phone)
  }

  @Test(arguments: First.allCases)
  func anEmptyServerTakesTheNewerOfTwoTextsBack(first: First) async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.write("first", at: 10)
    try await saveApart(phone, mac) { try await phone.edit(id, to: $0, at: $1) }
    try await emptyTheServer()

    try await syncInTurns((phone, mac), first: first)
    #expect(try await devicesWithout(["fourth"], (phone, mac)) == [])
  }

  @Test func anEditAfterARestoreReachesTheDeviceThatHeldTheSameNumberOfSaves() async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.write("first", at: 10)
    await phone.sync.syncNow()
    await mac.sync.syncNow()
    let copy = await fake.copy()
    try await phone.edit(id, to: "the phone's", at: 11)
    await pushAlone(phone)
    await fake.restore(copy)

    try await mac.edit(id, to: "the Mac's", at: 12)
    try await syncInTurns((phone, mac), first: .mac)
    #expect(try await devicesWithout(["the phone's", "copy: the Mac's"], (phone, mac)) == [])
  }

  /// What stands on the two devices as the server's database is lost: see `expected`.
  private func devicesApart(_ phone: Device, _ mac: Device) async throws -> ServerStandIn.Copy {
    let newerOnPhone = try await phone.write("phone 1", at: 1)
    let newerOnMac = try await phone.write("mac 1", at: 2)
    let savedApart = try await phone.write("first", at: 3)
    let lockedApart = try await phone.writeLocked("first secret", under: password, at: 4)
    let editedOnBoth = try await phone.write("both 1", at: 5)
    let lockedOnBoth = try await phone.writeLocked("both secret 1", under: password, at: 7)
    let deleted = try await phone.write("deleted since", at: 6)
    await phone.sync.syncNow()
    await mac.sync.syncNow()
    let copy = await fake.copy()

    try await saveApart(phone, mac) { text, now in
      try await phone.edit(savedApart, to: text, at: now)
      try await phone.editLocked(lockedApart, to: "\(text) secret", under: password, at: now)
    }
    try await phone.edit(newerOnPhone, to: "phone 2", at: 20)
    try await phone.delete(deleted, at: 21)
    await pushAlone(phone)
    try await mac.edit(newerOnMac, to: "mac 2", at: 22)
    await pushAlone(mac)
    try await phone.edit(editedOnBoth, to: "both, the phone's", at: 23)
    try await mac.edit(editedOnBoth, to: "both, the Mac's", at: 24)
    try await phone.editLocked(
      lockedOnBoth, to: "both secret, the phone's", under: password, at: 25)
    try await mac.editLocked(lockedOnBoth, to: "both secret, the Mac's", under: password, at: 26)
    return copy
  }

  private func expected(first: First) -> [String] {
    let (own, copied) = first == .phone ? ("Mac", "phone") : ("phone", "Mac")
    return [
      "phone 2", "mac 2", "fourth", "locked: fourth secret", "both, the \(own)'s",
      "copy: both, the \(copied)'s", "locked: both secret, the \(own)'s",
      "locked copy: both secret, the \(copied)'s", "deleted since",
    ]
  }

  @Test(arguments: First.allCases)
  func everyTextStaysOnAServerRestoredToAnOlderCopy(first: First) async throws {
    let (phone, mac) = try await devices()
    let copy = try await devicesApart(phone, mac)
    await fake.restore(copy)

    try await syncInTurns((phone, mac), first: first)
    #expect(try await devicesWithout(expected(first: first), (phone, mac)) == [])
  }

  @Test(arguments: First.allCases)
  func everyTextStaysOnAnEmptyServer(first: First) async throws {
    let (phone, mac) = try await devices()
    _ = try await devicesApart(phone, mac)
    try await emptyTheServer()

    try await syncInTurns((phone, mac), first: first)
    #expect(try await devicesWithout(expected(first: first), (phone, mac)) == [])
  }

  @Test(arguments: First.allCases)
  func aServerRestoredTwiceToOneCopyLosesNoTextOfEitherTime(first: First) async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.write("first", at: 1)
    let locked = try await phone.writeLocked("secret 1", under: password, at: 2)
    await phone.sync.syncNow()
    await mac.sync.syncNow()
    let copy = await fake.copy()

    try await phone.edit(id, to: "after the copy", at: 3)
    try await phone.editLocked(locked, to: "secret 2", under: password, at: 4)
    await pushAlone(phone)
    await fake.restore(copy)
    try await mac.edit(id, to: "after the first restore", at: 5)
    await pushAlone(mac)
    await fake.restore(copy)

    try await syncInTurns((phone, mac), first: first)
    let (own, copied) =
      first == .phone
      ? ("after the first restore", "after the copy")
      : ("after the copy", "after the first restore")
    #expect(
      try await devicesWithout([own, "copy: \(copied)", "locked: secret 2"], (phone, mac)) == [])
  }

  @Test(arguments: First.allCases)
  func whatWasTypedOfflineThroughARestoreMeetsWhatWasTypedAfterIt(first: First) async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.write("1", at: 1)
    let alone = try await phone.write("alone 1", at: 2)
    let locked = try await phone.writeLocked("secret 1", under: password, at: 3)
    await phone.sync.syncNow()
    let copy = await fake.copy()
    try await phone.edit(id, to: "2", at: 4)
    try await phone.edit(alone, to: "alone 2", at: 5)
    try await phone.editLocked(locked, to: "secret 2", under: password, at: 6)
    await phone.sync.syncNow()
    await mac.sync.syncNow()

    // The phone is offline from here on, until its turn
    try await phone.edit(id, to: "typed offline", at: 7)
    try await phone.edit(alone, to: "alone, typed offline", at: 8)
    try await phone.editLocked(locked, to: "secret, typed offline", under: password, at: 9)
    await fake.restore(copy)
    try await mac.edit(id, to: "typed after the restore", at: 10)

    try await syncInTurns((phone, mac), first: first)
    let (own, copied) =
      first == .phone
      ? ("typed after the restore", "typed offline") : ("typed offline", "typed after the restore")
    #expect(
      try await devicesWithout(
        [own, "copy: \(copied)", "alone, typed offline", "locked: secret, typed offline"],
        (phone, mac)) == [])
  }

  /// Two devices on one server which is then away for a long time, started again as it comes back: a note that one of
  /// them alone typed in has no copy.
  @Test(arguments: First.allCases)
  func aServerBackAfterALongTimeMakesNoCopyOfANoteThatOneDeviceEdited(first: First) async throws {
    let (phone, mac) = try await devices()
    let onPhone = try await phone.write("phone 1", at: 1)
    let onMac = try await phone.write("mac 1", at: 2)
    await phone.sync.syncNow()
    await mac.sync.syncNow()

    await fake.setNetworkDown(true)
    for turn in 2...4 {
      try await phone.edit(onPhone, to: "phone \(turn)", at: turn * 10)
      try await mac.edit(onMac, to: "mac \(turn)", at: turn * 10 + 1)
      await phone.sync.syncNow()
      await mac.sync.syncNow()
    }
    await fake.startAgain()
    await fake.setNetworkDown(false)

    try await syncInTurns((phone, mac), first: first)
    #expect(try await devicesWithout(["phone 4", "mac 4"], (phone, mac)) == [])
  }
}
