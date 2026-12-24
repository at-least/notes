public import CryptoKit
public import Foundation
public import NotesAPI
public import NotesCrypto
public import NotesSync

public func testID() -> String {
  UUID().uuidString.lowercased()
}

/// The clock every test's sync reads: two days after the fake server's clock starts, so a row's date reads "2 days ago".
public let testNow = FakeNotesAPI.clockStart + 2 * 86_400_000

public func makeKeyringData(key: SymmetricKey) throws -> Data {
  try cheapKeyring(masterKey: key, password: "test password 12")
}

/// 100 iterations keep the suite off the default 600,000-round PBKDF2, about 70 ms a call on the mini (2026-12-10).
public func makeKeyringData(key: SymmetricKey, password: String) throws -> Data {
  try cheapKeyring(masterKey: key, password: password)
}

public func makeLockedNote(_ text: String, password: String) throws -> (
  blob: LockedNote, key: LockedNoteKey
) {
  let key = try cheapLockedNoteKey(password: password)
  return (try NotesCrypto.sealLockedNote(text, key: key), key)
}

/// The text of `locked` sealed anew under another password, as a password change does.
public func reseal(_ locked: LockedNote, from old: String, to new: String) throws -> LockedNote {
  try NotesCrypto.sealLockedNote(
    NotesCrypto.unlockLockedNote(locked, password: old).text,
    key: cheapLockedNoteKey(password: new, toReseal: locked))
}

/// The client's settings are fixed ones, so no sentence it makes depends on the machine's.
public func makeClient(fake: FakeNotesAPI, key: SymmetricKey) async throws -> (
  store: LocalStore, sync: Sync
) {
  let store = try await openStore(at: tempStoreURL("unit"))
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = .gmt
  let sync = Sync(
    store: store, api: fake, locale: Locale(identifier: "en_US"), calendar: calendar,
    now: { testNow }, masterKey: { key })
  return (store, sync)
}

extension FakeNotesAPI {
  public func setNetworkDown(_ down: Bool) { self.networkDown = down }
  public func setLoseResponseAfterApply(_ lose: Bool) { self.losesResponseAfterApply = lose }
  public func setEditDuringPut(_ hook: (@Sendable (String) async -> Void)?) {
    self.editDuringPut = hook
  }
  /// The pushes land and the pull after them finds no server.
  public func setPullsDown(_ down: Bool) { self.pullsDown = down }
  public func setChangesWait(_ wait: (@Sendable () async -> Void)?) { self.changesWait = wait }
  public func setPutError(id: String, error: NotesAPIError?) { self.putErrors[id] = error }
  public func setMaxPageSize(_ size: Int) { self.maxPageSize = size }
}

struct FixtureWriteRefused: Error, CustomStringConvertible {
  let description: String
}

/// An edit typed over the text the row holds; `writeEdit` itself is for a test of an edit that meets another write.
public func editNote(_ store: LocalStore, _ id: String, to text: String, now: Int) async throws {
  guard let held = try await store.note(id: id)?.text,
    try await store.writeEdit(
      id: id, text: text, typedOver: held, ifRowIsLost: .dropsTheEdit, now: now, timeZone: .gmt)
      == .written(replacedTextIn: nil)
  else {
    throw FixtureWriteRefused(description: "the fixture's edit of \(id) did not land")
  }
}

public func lockNote(_ store: LocalStore, _ id: String, blob: LockedNote, now: Int) async throws {
  guard try await store.sealPlainNote(id: id, now: now, seal: { _ in blob }).isSealed else {
    throw FixtureWriteRefused(description: "the fixture's seal of \(id) did not land")
  }
}

public func setLockedBlob(
  _ store: LocalStore, _ id: String, from old: LockedNote, blob: LockedNote, now: Int
)
  async throws
{
  guard
    try await store.replaceLockedBlobs([BlobChange(id: id, expected: old, blob: blob)], now: now)
      .map(\.id) == [id]
  else {
    throw FixtureWriteRefused(description: "the fixture's new blob for \(id) did not land")
  }
}

extension EditAnswer {
  /// The note an edit typed into a locked note was kept in.
  public var copy: TypedCopy? {
    guard case .keptInCopy(let copy) = self else { return nil }
    return copy
  }
}

/// What a test waited or looked for and did not find.
public struct DidNot: Error, CustomStringConvertible {
  public let description: String

  public init(_ description: String) {
    self.description = description
  }
}

/// The versions a server gave: `SavedVersions` is made of its JSON alone.
public func saved(_ numbers: [String: Int]) -> SavedVersions {
  guard let data = try? JSONEncoder().encode(numbers),
    let versions = try? JSONDecoder().decode(SavedVersions.self, from: data)
  else { fatalError("\(numbers) are no saved versions") }
  return versions
}
