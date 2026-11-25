import CryptoKit
import Foundation
import Testing
@testable import NotesCrypto

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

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
    // A blob bound to one note id fails to open under another.
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.decryptNote(blob, id: "0b79ec50-2222-4fbd-8654-4566a6b1a222", key: key)
    }
}

@Test func decryptNoteRejectsUnknownFormatByte() throws {
    let key = NotesCrypto.generateMasterKey()
    let id = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
    var blob = try NotesCrypto.encryptNote("text", id: id, key: key)
    blob[0] = 0x02
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.decryptNote(blob, id: id, key: key)
    }
}

@Test func keyringUnlocksWithPassword() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "correct horse battery")
    let unlocked = try NotesCrypto.unwrapKeyring(keyring, password: "correct horse battery")
    #expect(unlocked.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
    // The wrong password opens nothing.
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

@Test func keyringMadeWithFewerIterationsStillUnwraps() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(
        masterKey: masterKey, password: "pw", iterations: 1000
    )
    let unlocked = try NotesCrypto.unwrapKeyring(keyring, password: "pw")
    #expect(unlocked.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
}

@Test func changePasswordAppliesRequestedIterations() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(
        masterKey: masterKey, password: "old pw", iterations: 1000
    )
    let changed = try NotesCrypto.changePassword(
        keyring, currentPassword: "old pw", newPassword: "new pw"
    )
    let blob = try JSONDecoder().decode(KeyringBlob.self, from: changed)
    #expect(blob.iterations == 600_000)
    let unlocked = try NotesCrypto.unwrapKeyring(changed, password: "new pw")
    #expect(unlocked.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
}

@Test func keyringBlobRecordsFormatOneAndDefaultWorkFactor() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "pw")
    let blob = try JSONDecoder().decode(KeyringBlob.self, from: keyring)
    #expect(blob.format == 1)
    #expect(blob.kdf == "pbkdf2-sha256")
    #expect(blob.iterations == 600_000)
    #expect(try NotesCrypto.keyringKeyID(keyring) == NotesCrypto.keyID(for: masterKey))
}

@Test func samePasswordMakesDifferentKeyrings() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let password = "same password"
    let first = try JSONDecoder().decode(
        KeyringBlob.self, from: NotesCrypto.makeKeyring(masterKey: masterKey, password: password)
    )
    let second = try JSONDecoder().decode(
        KeyringBlob.self, from: NotesCrypto.makeKeyring(masterKey: masterKey, password: password)
    )
    // Each wrap draws a fresh random salt.
    #expect(first.wraps.password.salt != second.wraps.password.salt)
    // Both still open with that password.
    #expect(try NotesCrypto.unwrapKeyring(
        NotesCrypto.makeKeyring(masterKey: masterKey, password: password), password: password
    ).withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
}

@Test func generateMasterKeyIs256Bits() {
    #expect(NotesCrypto.generateMasterKey().bitCount == 256)
}

@Test func keyIDMatchesKeyNotAnythingElse() {
    let key = NotesCrypto.generateMasterKey()
    let keyID = NotesCrypto.keyID(for: key)
    let same = NotesCrypto.keyID(for: key)
    #expect(keyID == same)
    #expect(keyID != NotesCrypto.keyID(for: NotesCrypto.generateMasterKey()))
    #expect(keyID.count == 16)
}

@Test func keyIDIsTheDomainPrefixedSHA256OfTheKey() {
    let key = SymmetricKey(data: Data(repeating: 0xab, count: 32))
    #expect(NotesCrypto.keyID(for: key) == "58a39b444f881d51")
}

@Test func deriveKeyMatchesPBKDF2TestVector() throws {
    let key = try NotesCrypto.deriveKey(
        password: Data("password".utf8), salt: Data("salt".utf8), iterations: 1
    )
    #expect(key.bitCount == 256)
    #expect(key.withUnsafeBytes(Data.init).hex == "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
}

@Test func deriveKeyThrowsOnZeroIterations() {
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.deriveKey(password: Data("pw".utf8), salt: Data(count: 16), iterations: 0)
    }
}
