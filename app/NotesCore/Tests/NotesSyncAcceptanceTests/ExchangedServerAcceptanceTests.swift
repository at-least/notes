import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

/// Two devices and a server that is stopped between two requests of one sync and started again, on another database or on
/// its own. No request fails meanwhile. The keyring that the sync read says nothing of what the server has by then.
@Suite(.temporaryFolder)
struct ExchangedServerAcceptanceTests {
  private let key = NotesCrypto.makeMasterKey()
  private let otherKey = NotesCrypto.makeMasterKey()
  private let fake = FakeNotesAPI()
  private let password: Password = "lock password 12"

  /// Between which two requests of the sync it happens.
  enum Moment: CaseIterable {
    case beforeTheFirstPut, betweenTwoPuts, betweenThePushAndThePull, betweenTwoPages
  }

  enum Other: CaseIterable {
    case empty, anotherInstalls
  }

  private func devices() async throws -> (phone: Device, mac: Device) {
    await fake.setKeyring(try makeKeyringData(key: key))
    return (try await Device(fake: fake, key: key), try await Device(fake: fake, key: key))
  }

  /// Has `act` run once, at `moment` of the next sync.
  private func at(_ moment: Moment, _ act: @escaping @Sendable () async -> Void) async {
    switch moment {
    case .beforeTheFirstPut: await fake.beforePut(1, act)
    case .betweenTwoPuts: await fake.beforePut(2, act)
    case .betweenThePushAndThePull: await fake.beforePage(1, act)
    case .betweenTwoPages:
      await fake.setMaxPageSize(1)
      await fake.beforePage(2, act)
    }
  }

  /// The database the server is started on in the place of the devices': another install's holds the note "theirs", and
  /// its keyring has the number that the devices' own has.
  private func database(of other: Other) async throws -> ServerStandIn.Copy {
    let server = FakeNotesAPI()
    if other == .anotherInstalls {
      await server.setKeyring(try makeKeyringData(key: otherKey))
      let theirs = try await Device(fake: server, key: otherKey)
      _ = try await theirs.write("theirs", at: 1)
      try await theirs.syncToIdle()
    }
    return await server.copy()
  }

  /// What the phone has to send: an edit, an edit of a locked note, a delete and a new note. The Mac has saved two notes
  /// that the phone has not seen, so that its pull has two pages where a page holds one row. The answer is the server's
  /// database as it stood before the Mac's two.
  @discardableResult
  private func phoneWithSomethingOfEachKindToSend(_ phone: Device, _ mac: Device) async throws
    -> ServerStandIn.Copy
  {
    let edited = try await phone.write("edited 1", at: 1)
    let locked = try await phone.writeLocked("secret 1", under: password, at: 2)
    let deleted = try await phone.write("deleted", at: 3)
    try await phone.syncToIdle()
    try await mac.syncToIdle()
    let older = await fake.copy()
    for number in 1...2 { _ = try await mac.write("the Mac's \(number)", at: 3 + number) }
    try await mac.syncToIdle()
    try await phone.edit(edited, to: "edited 2", at: 6)
    try await phone.editLocked(locked, to: "secret 2", under: password, at: 7)
    try await phone.delete(deleted, at: 8)
    _ = try await phone.write("new", at: 9)
    return older
  }

  private let whatBothHaveInTheEnd = [
    "edited 2", "locked: secret 2", "new", "the Mac's 1", "the Mac's 2",
  ]

  @Test(arguments: Moment.allCases, Other.allCases)
  func aServerStartedOnAnotherDatabaseWithinASyncGetsNothingAndEachNoteGoesOnWaiting(
    moment: Moment, other: Other
  ) async throws {
    let (phone, mac) = try await devices()
    try await phoneWithSomethingOfEachKindToSend(phone, mac)
    let theirs = try await database(of: other)
    let exchange = Exchange(of: fake, for: theirs)
    await at(moment) { await exchange.make() }

    let end = await phone.sync.syncNow()
    let own = try #require(await exchange.taken, "the sync ended before the exchange: \(end)")
    #expect(
      end == .serverWithoutTheNotes(other == .empty ? .noKeyring : .anotherKeyring))
    #expect(await fake.copy() == theirs, "the sync wrote into another database")

    // Each trigger finds the same, and writes no more
    let waiting = try await phone.store.notes().filter(\.isWaiting).map(\.id)
    #expect(await phone.sync.syncNow() == end)
    #expect(await fake.copy() == theirs)
    #expect(try await phone.store.notes().filter(\.isWaiting).map(\.id) == waiting)

    // What the server had taken by the exchange waits no more, and all the rest does
    let puts = await fake.putCalls()
    await fake.restore(own)
    for device in [phone, mac, phone] { try await device.syncToIdle() }
    let sentAfter = await fake.putCalls().dropFirst(puts.count)
    let takenBefore = moment == .beforeTheFirstPut ? 0 : moment == .betweenTwoPuts ? 1 : 4
    #expect(sentAfter.count == 4 - takenBefore, "a note went up again, or one never did")
    for device in [phone, mac] {
      #expect(try await device.texts(lockedUnder: password) == whatBothHaveInTheEnd)
      #expect(try await device.store.notes().filter(\.isWaiting) == [])
    }
  }

  @Test(arguments: Moment.allCases)
  func aRestartOnTheSameDatabaseWithinASyncIsNotSeenAndMakesNoCopy(moment: Moment) async throws {
    let (phone, mac) = try await devices()
    try await phoneWithSomethingOfEachKindToSend(phone, mac)
    await at(moment) { [fake] in await fake.startAgain() }

    try await phone.syncToIdle()
    #expect(try await phone.texts(lockedUnder: password) == whatBothHaveInTheEnd)
    #expect(try await phone.store.notes().filter(\.isWaiting) == [])
    try await mac.syncToIdle()
    #expect(try await mac.texts(lockedUnder: password) == whatBothHaveInTheEnd)
  }

  /// The keyring is the devices' own, so the same sync goes on with the older copy and gives back what the phone holds. A
  /// delete that the server took after the copy was made is the one thing no device can tell of.
  @Test(arguments: Moment.allCases)
  func anOlderCopyOfTheDatabasePutInItsPlaceWithinASyncGetsBackWhatItLost(moment: Moment)
    async throws
  {
    let (phone, mac) = try await devices()
    let older = try await phoneWithSomethingOfEachKindToSend(phone, mac)
    let exchange = Exchange(of: fake, for: older)
    await at(moment) { await exchange.make() }

    try await phone.syncToIdle()
    try #require(await exchange.taken != nil, "the sync ended before the exchange")
    let isDeleteLost = moment == .betweenThePushAndThePull || moment == .betweenTwoPages
    // The Mac's two are the phone's to give back where its pull had brought one
    let brought = moment == .betweenTwoPages ? ["the Mac's 1"] : []
    let lostDelete = isDeleteLost ? ["deleted"] : []
    #expect(
      try await phone.texts(lockedUnder: password)
        == (lostDelete + ["edited 2", "locked: secret 2", "new"] + brought))
    #expect(try await phone.store.notes().filter(\.isWaiting) == [], "one waits for a next sync")

    for device in [mac, phone] { try await device.syncToIdle() }
    for device in [phone, mac] {
      #expect(try await device.texts(lockedUnder: password) == lostDelete + whatBothHaveInTheEnd)
      #expect(try await device.store.notes().filter(\.isWaiting) == [])
    }
  }

  /// What cuts the sync's last run off before it comes to the note that the server refused.
  enum Before: CaseIterable {
    case aStartOfTheServer, aConflictThatLeavesSomethingToSend
  }

  /// The note goes up no more until the person acts, and no later run of the sync had come to it.
  @Test(arguments: Before.allCases)
  func aNoteRefusedInARunIsSaidThoughTheNextRunOfTheSyncFindsNoServer(before: Before)
    async throws
  {
    let (phone, mac) = try await devices()
    let big = try await phone.write("too much", at: 1)
    let other = try await phone.write("other", at: 2)
    for device in [phone, mac] { try await device.syncToIdle() }
    try await phone.edit(big, to: "far too much", at: 3)
    try await phone.edit(other, to: "other, typed on", at: 4)
    if before == .aConflictThatLeavesSomethingToSend {
      try await mac.edit(other, to: "the Mac's", at: 5)
      try await mac.syncToIdle()
    }
    await fake.setPutError(id: big, error: .tooLarge)
    let asked = await fake.keyringCalls()
    switch before {
    case .aStartOfTheServer:
      await fake.beforePut(1) { [fake] in
        await fake.startAgain()
        await fake.setNetworkDown(true)
      }
    case .aConflictThatLeavesSomethingToSend:
      await fake.setKeyringWait { [fake] in
        if await fake.keyringCalls() == asked + 2 { await fake.setNetworkDown(true) }
      }
    }

    #expect(
      await phone.sync.syncNow()
        == .failed("“far too much” is too large to sync. Shorten it or split it."))
    #expect(await fake.keyringCalls() == asked + 2, "no run came after the one that was refused")
    #expect(await phone.sync.syncNow() == .idle, "a sync that was refused nothing says so")
  }

  /// The person shortens the note, or deletes it, while the server is started again.
  @Test(arguments: [false, true])
  func aNoteRefusedInARunIsNotSaidOnceTheNextRunFindsNothingToRefuse(isDeleted: Bool) async throws {
    let (phone, _) = try await devices()
    let big = try await phone.write("too much", at: 1)
    _ = try await phone.write("other", at: 2)
    await fake.setPutError(id: big, error: .tooLarge)
    await fake.beforePut(1) { [fake] in
      await fake.startAgain()
      await fake.setPutError(id: big, error: nil)
      guard isDeleted else { return }
      do { try await phone.delete(big, at: 3) } catch { Issue.record(error) }
    }

    try await phone.syncToIdle()
    #expect(try await phone.texts() == (isDeleted ? ["other"] : ["other", "too much"]))
    #expect(try await phone.store.notes().filter(\.isWaiting) == [])
  }

  /// The second start comes in the run that sends what the conflict left, and a whole run lies between the two.
  @Test func twoStartsFarApartInOneSyncAreNotSeen() async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.write("first", at: 1)
    for device in [phone, mac] { try await device.syncToIdle() }
    try await mac.edit(id, to: "the Mac's", at: 2)
    try await mac.syncToIdle()
    try await phone.edit(id, to: "the phone's", at: 3)
    let puts = await fake.putCalls().count
    // The put that meets the first start, the one that meets the Mac's save, and the one behind that
    await fake.setEditDuringPut { [fake] _ in
      if [1, 3].contains(await fake.putCalls().count - puts) { await fake.startAgain() }
    }

    try await phone.syncToIdle()
    #expect(await fake.putCalls().count == puts + 5, "the starts did not come where they were to")
    try await mac.syncToIdle()
    for device in [phone, mac] {
      #expect(try await device.texts() == ["copy: the Mac's", "the phone's"])
    }
  }

  /// Another start before each put: no look at the server holds until the next request.
  @Test func aServerThatStartsAgainBeforeEachPutEndsTheSyncAsAProblemOfItsOwn() async throws {
    let (phone, mac) = try await devices()
    try await phoneWithSomethingOfEachKindToSend(phone, mac)
    await fake.setEditDuringPut { [fake] _ in await fake.startAgain() }
    let before = await fake.copy()
    let puts = await fake.putCalls().count

    #expect(
      await phone.sync.syncNow()
        == .retrying("Notes couldn't sync. The server had a problem. Notes will try again."))
    #expect(await fake.copy() == before)
    #expect(
      await fake.putCalls().count == puts + 2, "a run goes on past an answer of another start")

    await fake.setEditDuringPut(nil)
    try await phone.syncToIdle()
    #expect(try await phone.texts(lockedUnder: password) == whatBothHaveInTheEnd)
  }

  @Test func aServerThatStartsAgainBeforeEachPageEndsTheSyncAsAProblemOfItsOwn() async throws {
    let (phone, mac) = try await devices()
    _ = try await mac.write("the Mac's", at: 1)
    try await mac.syncToIdle()
    let pages = await fake.changeCalls().count
    // Not before a third page: a sync that begins again without a bound ends there too, and this test with it
    await fake.setChangesWait { [fake] in
      if await fake.changeCalls().count <= pages + 2 { await fake.startAgain() }
    }

    #expect(
      await phone.sync.syncNow()
        == .retrying("Notes couldn't sync. The server had a problem. Notes will try again."))
    #expect(await fake.changeCalls().count == pages + 2)
    #expect(try await phone.texts() == [], "a page of another start was written")

    await fake.setChangesWait(nil)
    try await phone.syncToIdle()
    #expect(try await phone.texts() == ["the Mac's"])
  }

  /// The answer of another start is to one transmission of the put: the system may have sent it before by itself, and the
  /// server have taken that one. So the note counts as one that the server may hold, and its delete goes up, for a note
  /// that was never saved too.
  @Test func aNoteWhoseFirstPutMetAnotherStartIsDeletedOnTheServerTooOnceDeleted() async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.write("never saved", at: 1)
    let theirs = try await database(of: .empty)
    let exchange = Exchange(of: fake, for: theirs)
    await at(.beforeTheFirstPut) { await exchange.make() }
    #expect(await phone.sync.syncNow() == .serverWithoutTheNotes(.noKeyring))
    let own = try #require(await exchange.taken)

    try await phone.delete(id, at: 2)
    await fake.restore(own)
    try await phone.syncToIdle()
    #expect(await fake.row(id: id)?.isDeleted == true)
    let puts = await fake.putCalls()
    try await phone.syncToIdle()
    #expect(await fake.putCalls() == puts, "the delete waits still")
    try await mac.syncToIdle()
    #expect(try await mac.texts() == [])
  }

  /// What the person did with the note while its save was on its way.
  enum Meanwhile: CaseIterable {
    case typedOn, deleted
  }

  /// The save is on the server though its sender was told of another start: it is this device's own.
  @Test(arguments: Meanwhile.allCases, [true, false])
  func aSaveTakenBeforeItsSecondTransmissionMetAnotherStartIsKnownForThisDevicesOwn(
    meanwhile: Meanwhile, isTheNotesFirst: Bool
  ) async throws {
    let (phone, mac) = try await devices()
    let id = try await phone.write("typed", at: 1)
    if !isTheNotesFirst {
      for device in [phone, mac] { try await device.syncToIdle() }
      try await phone.edit(id, to: "typed over", at: 2)
    }
    await fake.beforePut(1) {
      do {
        switch meanwhile {
        case .typedOn: try await phone.edit(id, to: "typed on", at: 3)
        case .deleted: try await phone.delete(id, at: 3)
        }
      } catch { Issue.record(error) }
    }
    await fake.startAgainAndHearTheNextPutTwice()

    for device in [phone, mac, phone] { try await device.syncToIdle() }
    for device in [phone, mac] {
      #expect(try await device.texts() == (meanwhile == .typedOn ? ["typed on"] : []))
    }
    #expect(try await phone.store.notes().filter(\.isWaiting) == [])
  }
}

/// A server started on another database, and the copy of its own that it had until then.
private actor Exchange {
  private let server: FakeNotesAPI
  private let other: ServerStandIn.Copy
  private(set) var taken: ServerStandIn.Copy?

  init(of server: FakeNotesAPI, for other: ServerStandIn.Copy) {
    self.server = server
    self.other = other
  }

  func make() async {
    taken = await server.copy()
    await server.restore(other)
  }
}
