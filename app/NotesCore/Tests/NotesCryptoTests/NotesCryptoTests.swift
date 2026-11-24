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

@Test func keyringUnlocksWithPasswordAndRecoveryCode() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let recoveryCode = NotesCrypto.makeRecoveryCode()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "correct horse battery", recoveryCode: recoveryCode)
    let fromPassword = try NotesCrypto.unwrapKeyring(keyring, secret: "correct horse battery", kind: .password)
    let fromRecovery = try NotesCrypto.unwrapKeyring(keyring, secret: recoveryCode, kind: .recovery)
    #expect(fromPassword.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
    #expect(fromRecovery.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
}

@Test func wrongSecretFails() throws {
    let keyring = try NotesCrypto.makeKeyring(
        masterKey: NotesCrypto.generateMasterKey(), password: "right password", recoveryCode: NotesCrypto.makeRecoveryCode()
    )
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unwrapKeyring(keyring, secret: "wrong password", kind: .password)
    }
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.unwrapKeyring(keyring, secret: NotesCrypto.makeRecoveryCode(), kind: .recovery)
    }
    // A password wrap opened as recovery fails: the authenticated data differs.
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.unwrapKeyring(keyring, secret: "right password", kind: .recovery)
    }
}

@Test func changePasswordKeepsMasterKeyAndDropsOldPassword() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let recoveryCode = NotesCrypto.makeRecoveryCode()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "old password 12", recoveryCode: recoveryCode)
    let changed = try NotesCrypto.changePassword(
        keyring, unlockSecret: recoveryCode, kind: .recovery, newPassword: "new password 34"
    )
    let unlockedAfterChange = try NotesCrypto.unwrapKeyring(changed, secret: "new password 34", kind: .password)
    #expect(unlockedAfterChange.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unwrapKeyring(changed, secret: "old password 12", kind: .password)
    }
    // The recovery wrap is untouched: the old recovery code still opens it.
    let recovered = try NotesCrypto.unwrapKeyring(changed, secret: recoveryCode, kind: .recovery)
    #expect(recovered.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
    // Wrong unlock secret produces nothing.
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.changePassword(keyring, unlockSecret: "nope", kind: .password, newPassword: "x 12345678")
    }
}

@Test func recoveryCodeInputIgnoresCaseSpacesDashes() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let recoveryCode = NotesCrypto.makeRecoveryCode()
    #expect(recoveryCode.count == 39) // 32 characters in 8 groups of 4 + 7 spaces
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "p 12345678", recoveryCode: recoveryCode)
    let sloppy = recoveryCode.lowercased().replacingOccurrences(of: " ", with: "-")
    let unlocked = try NotesCrypto.unwrapKeyring(keyring, secret: sloppy, kind: .recovery)
    #expect(unlocked.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
    #expect(throws: NotesCrypto.Error.badRecoveryCode) {
        try NotesCrypto.recoveryCodeBytes(from: "too short")
    }
}

@Test func keyIDMatchesKeyNotAnythingElse() throws {
    let key = NotesCrypto.generateMasterKey()
    let keyID = NotesCrypto.keyID(for: key)
    let same = NotesCrypto.keyID(for: key)
    #expect(keyID == same)
    #expect(keyID != NotesCrypto.keyID(for: NotesCrypto.generateMasterKey()))
    #expect(keyID.count == 16)
}
