import CryptoKit
import Foundation
import Testing
@testable import NotesCrypto

@Test func noteRoundTrip() throws {
    let key = NotesCrypto.generateMasterKey()
    let id = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
    let blob = try NotesCrypto.encryptNote("# 購物清單\n牛奶", id: id, key: key)
    #expect(blob.first == 0x01)
    let opened = try NotesCrypto.decryptNote(blob, id: id, key: key)
    #expect(opened == "# 購物清單\n牛奶")
    // A different key cannot open it.
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.decryptNote(blob, id: id, key: NotesCrypto.generateMasterKey())
    }
}

@Test func blobUnderAnotherIDFailsToOpen() throws {
    let key = NotesCrypto.generateMasterKey()
    let blob = try NotesCrypto.encryptNote("text", id: "0b79ec50-1111-4fbd-8654-4566a6b1a111", key: key)
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.decryptNote(blob, id: "0b79ec50-2222-4fbd-8654-4566a6b1a222", key: key)
    }
}

@Test func keyringUnlocksWithPassword() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "correct horse battery")
    let unlocked = try NotesCrypto.unwrapKeyring(keyring, password: "correct horse battery")
    #expect(unlocked.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
}

@Test func wrongPasswordFails() throws {
    let keyring = try NotesCrypto.makeKeyring(
        masterKey: NotesCrypto.generateMasterKey(), password: "right password"
    )
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unwrapKeyring(keyring, password: "wrong password")
    }
}

@Test func changePasswordKeepsMasterKeyAndDropsOldPassword() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "old password 12")
    let changed = try NotesCrypto.changePassword(
        keyring, currentPassword: "old password 12", newPassword: "new password 34"
    )
    let unlocked = try NotesCrypto.unwrapKeyring(changed, password: "new password 34")
    #expect(unlocked.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unwrapKeyring(changed, password: "old password 12")
    }
    // The wrong current password produces nothing.
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.changePassword(keyring, currentPassword: "nope", newPassword: "x 12345678")
    }
}

@Test func keyIDMatchesKeyNotAnythingElse() {
    let key = NotesCrypto.generateMasterKey()
    let keyID = NotesCrypto.keyID(for: key)
    let same = NotesCrypto.keyID(for: key)
    #expect(keyID == same)
    #expect(keyID != NotesCrypto.keyID(for: NotesCrypto.generateMasterKey()))
    #expect(keyID.count == 16)
}
