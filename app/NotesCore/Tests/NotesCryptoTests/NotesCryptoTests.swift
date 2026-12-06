import CryptoKit
import Foundation
import Testing

@testable import NotesCrypto

@Test func noteRoundTripsThroughTheMasterKey() throws {
    let key = NotesCrypto.generateMasterKey()
    let id = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
    let blob = try NotesCrypto.encryptNote("# 購物清單\n牛奶", id: id, key: key)
    #expect(blob.first == 0x01)
    let opened = try NotesCrypto.decryptNote(blob, id: id, key: key)
    #expect(opened == "# 購物清單\n牛奶")
}

@Test func noteBlobRefusesAnotherMasterKey() throws {
    let key = NotesCrypto.generateMasterKey()
    let id = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
    let blob = try NotesCrypto.encryptNote("text", id: id, key: key)
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.decryptNote(blob, id: id, key: NotesCrypto.generateMasterKey())
    }
}

@Test func noteBlobIsBoundToItsNoteID() throws {
    let key = NotesCrypto.generateMasterKey()
    let id = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
    let blob = try NotesCrypto.encryptNote("text", id: id, key: key)
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.decryptNote(blob, id: "0b79ec50-2222-4fbd-8654-4566a6b1a222", key: key)
    }
}

@Test func noteBlobWithAForeignFormatByteIsUnsupported() throws {
    let key = NotesCrypto.generateMasterKey()
    let id = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
    var blob = try NotesCrypto.encryptNote("text", id: id, key: key)
    blob[0] = 0x02
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.decryptNote(blob, id: id, key: key)
    }
}

@Test func keyringUnwrapsWithThePassword() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "correct horse battery")
    let unlocked = try NotesCrypto.unwrapKeyring(keyring, password: "correct horse battery")
    #expect(unlocked.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
}

@Test func keyringBlobRefusesAWrongPassword() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "correct horse battery")
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unwrapKeyring(keyring, password: "wrong password")
    }
}

@Test func changePasswordKeepsTheMasterKey() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "old password 12")
    let changed = try NotesCrypto.changePassword(
        keyring, currentPassword: "old password 12", newPassword: "new password 34"
    )
    let unlocked = try NotesCrypto.unwrapKeyring(changed, password: "new password 34")
    #expect(unlocked.withUnsafeBytes(Data.init) == masterKey.withUnsafeBytes(Data.init))
}

@Test func changePasswordDropsTheOldPassword() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "old password 12")
    let changed = try NotesCrypto.changePassword(
        keyring, currentPassword: "old password 12", newPassword: "new password 34"
    )
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unwrapKeyring(changed, password: "old password 12")
    }
}

@Test func changePasswordKeepsTheKeyID() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "old password 12")
    let changed = try NotesCrypto.changePassword(
        keyring, currentPassword: "old password 12", newPassword: "new password 34"
    )
    #expect(try NotesCrypto.keyringKeyID(changed) == NotesCrypto.keyID(for: masterKey))
}

@Test func changePasswordRefusesAWrongCurrentPassword() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "old password 12")
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.changePassword(keyring, currentPassword: "nope", newPassword: "x 12345678")
    }
}

@Test func changePasswordAppliesTheCurrentWorkFactor() throws {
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

@Test func keyringMadeWithFewerIterationsStillUnwraps() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(
        masterKey: masterKey, password: "pw", iterations: 1000
    )
    let unlocked = try NotesCrypto.unwrapKeyring(keyring, password: "pw")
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

@Test func keyringWrapDrawsAFreshSixteenByteSalt() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let first = try JSONDecoder().decode(
        KeyringBlob.self, from: NotesCrypto.makeKeyring(masterKey: masterKey, password: "pw")
    )
    let second = try JSONDecoder().decode(
        KeyringBlob.self, from: NotesCrypto.makeKeyring(masterKey: masterKey, password: "pw")
    )
    #expect(first.wraps.password.salt.count == 16)
    #expect(second.wraps.password.salt.count == 16)
    #expect(first.wraps.password.salt != second.wraps.password.salt)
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
    #expect(key.withUnsafeBytes(Data.init).hexEncoded == "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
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
    let (text, reopened) = try NotesCrypto.unlockLockedNote(blob, id: id, password: "correct horse battery")
    #expect(text == "私人日記\n今天的天氣")
    #expect(reopened == key)
}

@Test func isLockedNoteTellsLockedBlobsFromNoteBlobs() throws {
    let id = "0b79ec50-3333-4fbd-8654-4566a6b1a333"
    let (locked, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "pw 12345678", iterations: 100)
    let note = try NotesCrypto.encryptNote("text", id: id, key: NotesCrypto.generateMasterKey())
    #expect(NotesCrypto.isLockedNote(locked))
    #expect(!NotesCrypto.isLockedNote(note))
}

@Test func aKeyMadeWithoutTheTextSealsATextThatOpensUnderThePassword() throws {
    let id = "0b79ec50-3333-4fbd-8654-4566a6b1a333"
    let key = try NotesCrypto.makeLockedNoteKey(id: id, password: "correct horse battery", iterations: 100)
    let blob = try NotesCrypto.sealLockedNote("私人日記\n今天的天氣", key: key)
    #expect(NotesCrypto.isLockedNote(blob))
    let (text, reopened) = try NotesCrypto.unlockLockedNote(blob, id: id, password: "correct horse battery")
    #expect(text == "私人日記\n今天的天氣")
    #expect(reopened == key)
}

@Test func anEditSealedUnderAnOpenedNotesKeyOpensUnderTheSamePassword() throws {
    let id = "0b79ec50-3333-4fbd-8654-4566a6b1a333"
    let blob = try NotesCrypto.makeLockedNote(
        "私人日記\n今天的天氣", id: id, password: "correct horse battery", iterations: 100
    ).blob
    let opened = try NotesCrypto.unlockLockedNote(blob, id: id, password: "correct horse battery")
    let edited = try NotesCrypto.sealLockedNote("私人日記\n下雨了", key: opened.key)
    #expect(try NotesCrypto.openLockedNote(edited, key: opened.key) == "私人日記\n下雨了")
    #expect(try NotesCrypto.unlockLockedNote(edited, id: id, password: "correct horse battery").text == "私人日記\n下雨了")
}

@Test func lockedNoteRefusesAWrongPassword() throws {
    let id = "0b79ec50-4444-4fbd-8654-4566a6b1a444"
    let (blob, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "open sesame", iterations: 100)
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unlockLockedNote(blob, id: id, password: "wrong password")
    }
}

@Test func lockedNoteIsBoundToItsNoteID() throws {
    let id = "0b79ec50-4444-4fbd-8654-4566a6b1a444"
    let (blob, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "open sesame", iterations: 100)
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unlockLockedNote(blob, id: "0b79ec50-5555-4fbd-8654-4566a6b1a555", password: "open sesame")
    }
}

@Test func anOpenThenSealUnderANewPasswordRetiresTheOldKey() throws {
    let id = "0b79ec50-7777-4fbd-8654-4566a6b1a777"
    let (blob, oldKey) = try NotesCrypto.makeLockedNote("secret", id: id, password: "old password 12", iterations: 100)
    let (text, _) = try NotesCrypto.unlockLockedNote(blob, id: id, password: "old password 12")
    let (sealed, newKey) = try NotesCrypto.makeLockedNote(text, id: id, password: "new password 34", iterations: 100)
    #expect(try NotesCrypto.unlockLockedNote(sealed, id: id, password: "new password 34").text == "secret")
    #expect(try NotesCrypto.openLockedNote(sealed, key: newKey) == "secret")
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.openLockedNote(sealed, key: oldKey)
    }
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unlockLockedNote(sealed, id: id, password: "old password 12")
    }
}

@Test func aSealWritesTheRequestedWorkFactor() throws {
    let id = "0b79ec50-eeee-4fbd-8654-4566a6b1eeee"
    let (blob, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "old password 12", iterations: 100)
    let (text, _) = try NotesCrypto.unlockLockedNote(blob, id: id, password: "old password 12")
    let sealed = try NotesCrypto.makeLockedNote(text, id: id, password: "new password 34", iterations: 1000).blob
    let iterationsStart = 1 + NotesCrypto.saltLength
    let iterationsRange = iterationsStart..<iterationsStart + NotesCrypto.lockedIterationsLength
    #expect(NotesCrypto.bigEndianUInt32Value(sealed.subdata(in: iterationsRange)) == 1000)
    #expect(try NotesCrypto.unlockLockedNote(sealed, id: id, password: "new password 34").text == "secret")
}

@Test func eachSealDrawsAFreshSalt() throws {
    let id = "0b79ec50-bbbb-4fbd-8654-4566a6b1bbbb"
    let (blob, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "old password 12", iterations: 100)
    let (text, _) = try NotesCrypto.unlockLockedNote(blob, id: id, password: "old password 12")
    let saltRange = 1..<1 + NotesCrypto.saltLength
    let first = try NotesCrypto.makeLockedNote(text, id: id, password: "new password 34", iterations: 100).blob
    let second = try NotesCrypto.makeLockedNote(text, id: id, password: "new password 34", iterations: 100).blob
    let originalSalt = blob.subdata(in: saltRange)
    let firstSalt = first.subdata(in: saltRange)
    let secondSalt = second.subdata(in: saltRange)
    #expect(firstSalt.count == 16)
    #expect(originalSalt != firstSalt)
    #expect(firstSalt != secondSalt)
    #expect(originalSalt != secondSalt)
}

@Test(arguments: [-1, 0, 4_294_967_296])
func aKeyringWithAWorkFactorOutOfRangeIsRefusedNotTrapped(iterations: Int) throws {
    let made = try NotesCrypto.makeKeyring(
        masterKey: NotesCrypto.generateMasterKey(), password: "p 12345678", iterations: 100)
    var json = try #require(try JSONSerialization.jsonObject(with: made) as? [String: Any])
    json["iterations"] = iterations
    let damaged = try JSONSerialization.data(withJSONObject: json)
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.unwrapKeyring(damaged, password: "p 12345678")
    }
}

@Test func aKeyringOfAnotherFormatIsRefusedByEveryReader() throws {
    let made = try NotesCrypto.makeKeyring(
        masterKey: NotesCrypto.generateMasterKey(), password: "p 12345678", iterations: 100)
    var json = try #require(try JSONSerialization.jsonObject(with: made) as? [String: Any])
    json["format"] = 2
    let foreign = try JSONSerialization.data(withJSONObject: json)
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.unwrapKeyring(foreign, password: "p 12345678")
    }
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.keyringKeyID(foreign)
    }
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.changePassword(foreign, currentPassword: "p 12345678", newPassword: "q 12345678")
    }
}

@Test func aKeyringNamingAnotherKDFIsRefusedByEveryReader() throws {
    let password = "p 12345678"
    let made = try NotesCrypto.makeKeyring(masterKey: NotesCrypto.generateMasterKey(), password: password, iterations: 100)
    var json = try #require(try JSONSerialization.jsonObject(with: made) as? [String: Any])
    json["kdf"] = "argon2id"
    let foreign = try JSONSerialization.data(withJSONObject: json)
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.unwrapKeyring(foreign, password: password)
    }
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.keyringKeyID(foreign)
    }
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.changePassword(foreign, currentPassword: password, newPassword: "q 12345678")
    }
}

@Test func truncatedLockedBlobIsUnsupportedFormat() throws {
    let id = "0b79ec50-8888-4fbd-8654-4566a6b1a888"
    let (blob, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "p 12345678", iterations: 100)
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.unlockLockedNote(blob.prefix(30), id: id, password: "p 12345678")
    }
}

@Test func aHeaderOnlyLockedBlobIsTamperingNotAnUnknownFormat() throws {
    let id = "0b79ec50-8888-4fbd-8654-4566a6b1a888"
    let (blob, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "p 12345678", iterations: 100)
    let headerLength =
        1 + NotesCrypto.saltLength + NotesCrypto.lockedIterationsLength
        + NotesCrypto.lockedWrapLength
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unlockLockedNote(blob.prefix(headerLength), id: id, password: "p 12345678")
    }
}

@Test func lockedNoteBlobHasTheFixedWidthLayout() throws {
    let id = "0b79ec50-9999-4fbd-8654-4566a6b1a999"
    let text = "secret"
    let (blob, _) = try NotesCrypto.makeLockedNote(text, id: id, password: "p 12345678", iterations: 1000)
    let iterationsStart = 1 + NotesCrypto.saltLength
    let wrapStart = iterationsStart + NotesCrypto.lockedIterationsLength
    let noteStart = wrapStart + NotesCrypto.lockedWrapLength
    #expect(blob.first == NotesCrypto.lockedFormatVersion)
    #expect(NotesCrypto.bigEndianUInt32Value(blob.subdata(in: iterationsStart..<wrapStart)) == 1000)
    #expect(blob.count == noteStart + 12 + text.utf8.count + 16)
}

@Test func openLockedNoteRejectsABlobWithUnknownFormatByte() throws {
    let id = "0b79ec50-ffff-4fbd-8654-4566a6b1ffff"
    let (blob, key) = try NotesCrypto.makeLockedNote("secret", id: id, password: "p 12345678", iterations: 100)
    var foreign = blob
    foreign[0] = 0x03
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.openLockedNote(foreign, key: key)
    }
}

@Test func openLockedNoteRefusesABlobShorterThanItsHeaderAsAnotherFormat() throws {
    let id = "0b79ec50-aaaa-4fbd-8654-4566a6b1aaaa"
    let (blob, key) = try NotesCrypto.makeLockedNote("secret", id: id, password: "p 12345678", iterations: 100)
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.openLockedNote(Data(), key: key)
    }
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.openLockedNote(blob.prefix(30), key: key)
    }
}

@Test func makeLockedNoteDefaultsToTheCurrentWorkFactor() throws {
    let id = "0b79ec50-cccc-4fbd-8654-4566a6b1cccc"
    let (blob, _) = try NotesCrypto.makeLockedNote("secret", id: id, password: "p 12345678")
    let iterationsStart = 1 + NotesCrypto.saltLength
    let iterationsRange = iterationsStart..<iterationsStart + NotesCrypto.lockedIterationsLength
    #expect(NotesCrypto.bigEndianUInt32Value(blob.subdata(in: iterationsRange)) == 600_000)
}
