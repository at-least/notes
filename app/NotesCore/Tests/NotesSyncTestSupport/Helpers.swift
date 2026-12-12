import CryptoKit
import Foundation
import NotesAPI
import NotesSync

@testable import NotesCrypto

public func testID() -> String {
    UUID().uuidString.lowercased()
}

/// The clock every test's sync reads: two days after the fake server's clock starts, so a row's date reads "2 days ago".
public let testNow = FakeNotesAPI.clockStart + 2 * 86_400_000

public func tempStoreURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("notescore-\(name)-\(UUID().uuidString).sqlite3")
}

public func makeKeyringData(key: SymmetricKey) throws -> Data {
    try NotesCrypto.makeKeyring(
        masterKey: key, password: "test password 12", iterations: 100
    )
}

/// 100 iterations keep the suite off the default 600,000-round PBKDF2, about 70 ms a call on the mini (2026-12-10).
public func makeKeyringData(key: SymmetricKey, password: String) throws -> Data {
    try NotesCrypto.makeKeyring(masterKey: key, password: password, iterations: 100)
}

public func makeLockedNoteData(
    _ text: String, id: String, password: String
) throws -> (blob: Data, key: LockedNoteKey) {
    let key = try NotesCrypto.makeLockedNoteKey(id: id, password: password, iterations: 100)
    return (try NotesCrypto.sealLockedNote(text, key: key), key)
}

/// The client's settings are fixed ones, so no sentence it makes depends on the machine's.
public func makeClient(fake: FakeNotesAPI, key: SymmetricKey) async throws -> (store: LocalStore, sync: Sync) {
    let store = try await LocalStore.open(path: tempStoreURL("unit"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let sync = Sync(
        store: store, api: fake, locale: Locale(identifier: "en_US"), calendar: calendar, now: { testNow }, masterKey: { key })
    return (store, sync)
}

extension FakeNotesAPI {
    public func setNetworkDown(_ down: Bool) { self.networkDown = down }
    public func setLoseResponseAfterApply(_ lose: Bool) { self.losesResponseAfterApply = lose }
    public func setEditDuringPut(_ hook: (@Sendable (String) async -> Void)?) { self.editDuringPut = hook }
    public func setChangesWait(_ wait: (@Sendable () async -> Void)?) { self.changesWait = wait }
    public func setPutError(id: String, error: NotesAPIError?) { self.putErrors[id] = error }
    public func setMaxPageSize(_ size: Int) { self.maxPageSize = size }
}

struct FixtureWriteRefused: Error, CustomStringConvertible {
    let description: String
}

public func lockNote(_ store: LocalStore, _ id: String, blob: Data, now: Int) async throws {
    guard try await store.sealPlainNote(id: id, now: now, seal: { _ in blob }) else {
        throw FixtureWriteRefused(description: "the fixture's seal of \(id) did not land")
    }
}

public func setLockedBlob(_ store: LocalStore, _ id: String, from old: Data, blob: Data, now: Int) async throws {
    guard try await store.replaceLockedBlobs([BlobChange(id: id, expected: old, blob: blob)], now: now) == [id] else {
        throw FixtureWriteRefused(description: "the fixture's new blob for \(id) did not land")
    }
}
