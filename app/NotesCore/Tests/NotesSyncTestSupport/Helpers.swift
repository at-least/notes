import CryptoKit
import Foundation
import NotesAPI
import NotesSync

@testable import NotesCrypto

public func testID() -> String {
    UUID().uuidString.lowercased()
}

public func tempStoreURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("notescore-\(name)-\(UUID().uuidString).sqlite3")
}

public func makeKeyringData(key: SymmetricKey) throws -> Data {
    try NotesCrypto.makeKeyring(
        masterKey: key, password: "test password 12", iterations: 100
    )
}

/// The password-parameterized form: the same 100-iteration work factor,
/// low enough to keep the ~1 s PBKDF2 out of the suite — production takes
/// none.
public func makeKeyringData(key: SymmetricKey, password: String) throws -> Data {
    try NotesCrypto.makeKeyring(masterKey: key, password: password, iterations: 100)
}

/// A locked note sealed at the tests' 100-iteration work factor — low
/// enough to keep the ~1 s PBKDF2 out of the suite; production takes none.
public func makeLockedNoteData(
    _ text: String, id: String, password: String
) throws -> (blob: Data, key: LockedNoteKey) {
    try NotesCrypto.makeLockedNote(text, id: id, password: password, iterations: 100)
}

public func makeClient(fake: FakeNotesAPI, key: SymmetricKey) throws -> (store: LocalStore, sync: Sync) {
    let store = try LocalStore(path: tempStoreURL("unit"))
    let sync = Sync(store: store, api: fake, masterKey: { key })
    return (store, sync)
}

extension FakeNotesAPI {
    public func setNetworkDown(_ down: Bool) { self.networkDown = down }
    public func setLoseResponseAfterApply(_ lose: Bool) { self.losesResponseAfterApply = lose }
    public func setEditDuringPut(_ hook: (@Sendable (String) -> Void)?) { self.editDuringPut = hook }
    public func setChangesWait(_ wait: (@Sendable () async -> Void)?) { self.changesWait = wait }
    public func setPutError(id: String, error: NotesAPIError?) { self.putErrors[id] = error }
    public func setMaxPageSize(_ size: Int) { self.maxPageSize = size }
}

/// A fixture's store write did not land: the row was not in the state the
/// fixture needs.
struct FixtureWriteRefused: Error, CustomStringConvertible {
    let description: String
}

/// A fixture's seal of a plain row `id`: the store write a lock makes.
public func lockNote(_ store: LocalStore, _ id: String, blob: Data, now: Int) throws {
    guard try store.sealPlainNote(id: id, now: now, seal: { _ in blob }) else {
        throw FixtureWriteRefused(description: "the fixture's seal of \(id) did not land")
    }
}

/// A fixture's new blob for the locked row `id`, which must hold `old`: the
/// store write a rewrap or an open copy's edit makes.
public func setLockedBlob(_ store: LocalStore, _ id: String, from old: Data, blob: Data, now: Int) throws {
    guard try store.replaceLockedBlobs([BlobChange(id: id, expected: old, blob: blob)], now: now) == [id] else {
        throw FixtureWriteRefused(description: "the fixture's new blob for \(id) did not land")
    }
}
