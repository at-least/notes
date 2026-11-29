import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync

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

public func makeClient(fake: FakeNotesAPI, key: SymmetricKey) throws -> (store: LocalStore, sync: Sync) {
    let store = try LocalStore(path: tempStoreURL("unit"))
    let sync = Sync(store: store, api: fake, masterKey: { key })
    return (store, sync)
}

extension FakeNotesAPI {
    public func setNetworkDown(_ down: Bool) { self.networkDown = down }
    public func setLoseResponseAfterApply(_ lose: Bool) { self.loseResponseAfterApply = lose }
    public func setEditDuringPut(_ hook: (@Sendable (String) -> Void)?) { self.editDuringPut = hook }
    public func setChangesWait(_ wait: (@Sendable () async -> Void)?) { self.changesWait = wait }
    public func setPutError(id: String, error: NotesAPIError?) { self.putErrors[id] = error }
    public func setMaxPageSize(_ size: Int) { self.maxPageSize = size }
}
