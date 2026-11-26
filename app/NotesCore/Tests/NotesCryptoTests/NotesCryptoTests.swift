import CryptoKit
import Foundation
import Testing

@testable import NotesCrypto

extension Data {
    fileprivate var hex: String { map { String(format: "%02x", $0) }.joined() }
}

@Test func noteRoundTrip() throws {
    let key = NotesCrypto.generateMasterKey()
    let id = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
    let blob = try NotesCrypto.encryptNote("# 購物清單\n牛奶", id: id, key: key)
    #expect(blob.first == 0x01)
    let opened = try NotesCrypto.decryptNote(blob, id: id, key: key)
    #expect(opened == "# 購物清單\n牛奶")
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.decryptNote(blob, id: id, key: NotesCrypto.generateMasterKey())
    }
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
    #expect(
        try NotesCrypto.unwrapKeyring(
            NotesCrypto.makeKeyring(masterKey: masterKey, password: password), password: password
        ).withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
}

@Test func generateMasterKeyIs256Bits() {
    #expect(NotesCrypto.generateMasterKey().bitCount == 256)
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

@Test func lockedNoteRoundTripsThroughThePassword() throws {
    let id = "0b79ec50-3333-4fbd-8654-4566a6b1a333"
    let (blob, key) = try NotesCrypto.makeLockedNote(
        "私人日記\n今天的天氣", id: id, password: "correct horse battery", iterations: 100
    )
    #expect(blob.first == 0x02)
    #expect(NotesCrypto.blobIsLockedNote(blob))
    let (text, reopened) = try NotesCrypto.unlockLockedNote(blob, id: id, password: "correct horse battery")
    #expect(text == "私人日記\n今天的天氣")
    #expect(reopened == key)
    let resealed = try NotesCrypto.resealLockedNote("私人日記\n下雨了", id: id, blob: blob, key: key)
    let edited = try NotesCrypto.openLockedNote(resealed, id: id, key: key)
    #expect(edited == "私人日記\n下雨了")
    // The reseal keeps the original wrap: the same password still opens it.
    let resealedText = try NotesCrypto.unlockLockedNote(resealed, id: id, password: "correct horse battery").text
    #expect(resealedText == "私人日記\n下雨了")
}

@Test func lockedNoteRejectsWrongPasswordAndMovedBlobs() throws {
    let id = "0b79ec50-4444-4fbd-8654-4566a6b1a444"
    let (blob, key) = try NotesCrypto.makeLockedNote("secret", id: id, password: "open sesame", iterations: 100)
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unlockLockedNote(blob, id: id, password: "wrong password")
    }
    // A locked blob moved to another id must not open: wrap and note are both
    // bound to the id.
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unlockLockedNote(blob, id: "0b79ec50-5555-4fbd-8654-4566a6b1a555", password: "open sesame")
    }
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.openLockedNote(blob, id: "0b79ec50-5555-4fbd-8654-4566a6b1a555", key: key)
    }
}

@Test func rewrapChangesTheWrapButKeepsTheContent() throws {
    let id = "0b79ec50-7777-4fbd-8654-4566a6b1a777"
    let (blob, oldKey) = try NotesCrypto.makeLockedNote("secret", id: id, password: "old password 12", iterations: 100)
    let rewrapped = try NotesCrypto.rewrapLockedNote(
        blob, id: id, currentPassword: "old password 12", newPassword: "new password 34", iterations: 100
    )
    // A fresh salt seals a fresh note key: the new password and its key open
    // the rewrapped blob, the old key does not.
    let (text, newKey) = try NotesCrypto.unlockLockedNote(rewrapped, id: id, password: "new password 34")
    #expect(text == "secret")
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.openLockedNote(rewrapped, id: id, key: oldKey)
    }
    let opened = try NotesCrypto.openLockedNote(rewrapped, id: id, key: newKey)
    #expect(opened == "secret")
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.rewrapLockedNote(blob, id: id, currentPassword: "nope", newPassword: "new password 34", iterations: 100)
    }
}

@Test func truncatedLockedBlobIsUnsupportedFormat() throws {
    let id = "0b79ec50-8888-4fbd-8654-4566a6b1a888"
    let (blob, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "p 12345678", iterations: 100)
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.unlockLockedNote(blob.prefix(30), id: id, password: "p 12345678")
    }
}

@Test func lockedNoteBlobHasTheFixedWidthLayout() throws {
    let id = "0b79ec50-9999-4fbd-8654-4566a6b1a999"
    let text = "secret"
    let (blob, key) = try NotesCrypto.makeLockedNote(text, id: id, password: "p 12345678", iterations: 100)
    let iterationsStart = 1 + NotesCrypto.lockedSaltLength
    let wrapStart = iterationsStart + NotesCrypto.lockedIterationsLength
    let noteStart = wrapStart + NotesCrypto.lockedWrapLength
    #expect(blob.first == NotesCrypto.lockedFormatVersion)
    // The salt is the fixed-width 16 the layout reserves; readers with no
    // length field rely on that.
    #expect(key.salt.count == 16)
    #expect(blob.subdata(in: 1..<iterationsStart) == key.salt)
    #expect(NotesCrypto.u32BEValue(blob.subdata(in: iterationsStart..<wrapStart)) == 100)
    // The note box is a combined AES-GCM box: 12-byte nonce, ciphertext,
    // 16-byte tag.
    #expect(blob.count == noteStart + 12 + text.utf8.count + 16)
}

@Test func resealRejectsABlobWithUnknownFormatByte() throws {
    let id = "0b79ec50-aaaa-4fbd-8654-4566a6b1aaaa"
    let (blob, key) = try NotesCrypto.makeLockedNote("secret", id: id, password: "p 12345678", iterations: 100)
    var foreign = blob
    foreign[0] = 0x03
    // A blob that is not a locked note is a format error, not something to
    // re-encrypt over: reseal reads the wrap header with no other check.
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.resealLockedNote("edited", id: id, blob: foreign, key: key)
    }
}

@Test func rewrapLockedNoteDrawsAFreshSalt() throws {
    let id = "0b79ec50-bbbb-4fbd-8654-4566a6b1bbbb"
    let (blob, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "old password 12", iterations: 100)
    let rewrapped = try NotesCrypto.rewrapLockedNote(
        blob, id: id, currentPassword: "old password 12", newPassword: "new password 34", iterations: 100
    )
    let saltRange = 1..<1 + NotesCrypto.lockedSaltLength
    // The rewrap seals under a new random salt, not the old blob's.
    #expect(rewrapped.subdata(in: saltRange) != blob.subdata(in: saltRange))
}
