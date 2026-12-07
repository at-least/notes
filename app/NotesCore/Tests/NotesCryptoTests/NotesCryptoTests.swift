import CryptoKit
import Foundation
import Testing

@testable import NotesCrypto

private let noteID = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
private let password = "p 12345678"

private func bytes(_ key: SymmetricKey) -> Data {
    key.withUnsafeBytes(Data.init)
}

/// Opens a box this build sealed with CryptoKit alone, the way a reader written from the format opens it.
private func openAsTheFormatDoes(_ box: Data, key: SymmetricKey, associatedData: String) throws -> Data {
    let sealed = try AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: box.prefix(12)), ciphertext: box.dropFirst(12).dropLast(16), tag: box.suffix(16))
    return try AES.GCM.open(sealed, using: key, authenticating: Data(associatedData.utf8))
}

private func keyringWith(_ field: String, setTo value: any Sendable) throws -> Data {
    let made = try NotesCrypto.makeKeyring(masterKey: NotesCrypto.generateMasterKey(), password: password, iterations: 100)
    var json = try #require(try JSONSerialization.jsonObject(with: made) as? [String: Any])
    json[field] = value
    return try JSONSerialization.data(withJSONObject: json)
}

/// Through the build's own reader, where it keeps the rounds: a build that misreads the header is refused before the
/// KDF runs on what it read.
private func workFactor(ofLocked blob: Data) -> Int {
    NotesCrypto.bigEndianUInt32Value(blob.subdata(in: 17..<21))
}

// MARK: A note blob under the master key

@Test func aNoteBlobStartsWithTheFormatsByte() throws {
    let blob = try NotesCrypto.encryptNote("text", id: noteID, key: NotesCrypto.generateMasterKey())
    #expect(blob.first == 0x01)
}

@Test func aNoteRoundTripsThroughTheMasterKey() throws {
    let key = NotesCrypto.generateMasterKey()
    let blob = try NotesCrypto.encryptNote("# 購物清單\n牛奶", id: noteID, key: key)
    #expect(try NotesCrypto.decryptNote(blob, id: noteID, key: key) == "# 購物清單\n牛奶")
}

@Test func aNoteBlobRefusesAnotherMasterKey() throws {
    let blob = try NotesCrypto.encryptNote("text", id: noteID, key: NotesCrypto.generateMasterKey())
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.decryptNote(blob, id: noteID, key: NotesCrypto.generateMasterKey())
    }
}

@Test func aNoteBlobIsBoundToItsNoteID() throws {
    let key = NotesCrypto.generateMasterKey()
    let blob = try NotesCrypto.encryptNote("text", id: noteID, key: key)
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.decryptNote(blob, id: "0b79ec50-2222-4fbd-8654-4566b1a222", key: key)
    }
}

@Test func aNoteBlobOfAnotherFormatIsRefusedAsThat() throws {
    let key = NotesCrypto.generateMasterKey()
    var blob = try NotesCrypto.encryptNote("text", id: noteID, key: key)
    blob[0] = 0x02
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.decryptNote(blob, id: noteID, key: key)
    }
}

@Test func aSealedNoteCarriesTheFormatsAssociatedData() throws {
    let key = NotesCrypto.generateMasterKey()
    let blob = try NotesCrypto.encryptNote("text", id: noteID, key: key)
    let opened = try openAsTheFormatDoes(blob.dropFirst(), key: key, associatedData: "notes/v1/note/\(noteID)")
    #expect(opened == Data("text".utf8))
}

// MARK: Keys and the KDF

@Test func aGeneratedMasterKeyIs256Bits() {
    #expect(NotesCrypto.generateMasterKey().bitCount == 256)
}

@Test func aKeyIDIsTheDomainPrefixedSHA256OfTheKey() {
    let key = SymmetricKey(data: Data(repeating: 0xab, count: 32))
    #expect(NotesCrypto.keyID(for: key) == "58a39b444f881d51")
}

@Test func aDerivedKeyIsPBKDF2HMACSHA256Of256Bits() throws {
    let key = try NotesCrypto.deriveKey(password: Data("password".utf8), salt: Data("salt".utf8), iterations: 1)
    #expect(key.bitCount == 256)
    #expect(bytes(key).hexEncoded == "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
}

// MARK: The keyring

@Test func aKeyringUnwrapsToTheMasterKeyUnderItsPassword() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try NotesCrypto.makeKeyring(masterKey: masterKey, password: password, iterations: 1000)
    #expect(bytes(try NotesCrypto.unwrapKeyring(keyring, password: password)) == bytes(masterKey))
}

@Test func aKeyringRefusesAWrongPassword() throws {
    let keyring = try NotesCrypto.makeKeyring(masterKey: NotesCrypto.generateMasterKey(), password: password, iterations: 100)
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unwrapKeyring(keyring, password: "wrong password")
    }
}

@Test func aKeyringWrapIsBoundToTheFormatsOwnDomain() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let keyring = try JSONDecoder().decode(
        KeyringBlob.self, from: NotesCrypto.makeKeyring(masterKey: masterKey, password: password, iterations: 100))
    let wrappingKey = try NotesCrypto.deriveKey(
        password: Data(password.utf8), salt: keyring.wraps.password.salt, iterations: 100)
    let opened = try openAsTheFormatDoes(
        keyring.wraps.password.sealed, key: wrappingKey, associatedData: "notes/v1/keyring/password")
    #expect(opened == bytes(masterKey))
}

@Test func aKeyringWrapDrawsAFreshSixteenByteSalt() throws {
    let masterKey = NotesCrypto.generateMasterKey()
    let salts = try (1...2).map { _ in
        try JSONDecoder().decode(
            KeyringBlob.self, from: NotesCrypto.makeKeyring(masterKey: masterKey, password: password, iterations: 100)
        ).wraps.password.salt
    }
    #expect(salts.allSatisfy { $0.count == 16 }, "salts of \(salts.map(\.count)) bytes")
    #expect(salts[0] != salts[1])
}

@Test func aKeyringSealedWithTheDefaultWorkFactorRecords600_000Iterations() throws {
    let keyring = try NotesCrypto.makeKeyring(masterKey: NotesCrypto.generateMasterKey(), password: password)
    #expect(try JSONDecoder().decode(KeyringBlob.self, from: keyring).iterations == 600_000)
}

@Test func aKeyringThisBuildWritesNamesItsFormatAndKDF() throws {
    let keyring = try NotesCrypto.makeKeyring(masterKey: NotesCrypto.generateMasterKey(), password: password)
    let record = try JSONDecoder().decode(KeyringBlob.self, from: keyring)
    #expect(record.format == 1)
    #expect(record.kdf == "pbkdf2-sha256")
}

private let foreignFields: [(field: String, value: any Sendable)] = [("format", 2), ("kdf", "argon2id")]

@Test(arguments: foreignFields)
func aKeyringOfAnotherFormatOrKDFIsRefusedByEveryReader(field: String, value: any Sendable) throws {
    let foreign = try keyringWith(field, setTo: value)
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

@Test(arguments: [-1, 0, 4_294_967_296])
func aKeyringWithAWorkFactorPBKDF2CannotTakeIsRefusedNotTrapped(iterations: Int) throws {
    let damaged = try keyringWith("iterations", setTo: iterations)
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.unwrapKeyring(damaged, password: password)
    }
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.changePassword(damaged, currentPassword: password, newPassword: "q 12345678")
    }
}

// MARK: A password change

private func keyringUnderTheOldPassword() throws -> (keyring: Data, masterKey: SymmetricKey) {
    let masterKey = NotesCrypto.generateMasterKey()
    return (try NotesCrypto.makeKeyring(masterKey: masterKey, password: "old password 12", iterations: 100), masterKey)
}

@Test func aChangedKeyringUnwrapsToTheSameMasterKeyUnderTheNewPassword() throws {
    let (keyring, masterKey) = try keyringUnderTheOldPassword()
    let changed = try NotesCrypto.changePassword(keyring, currentPassword: "old password 12", newPassword: "new password 34")
    #expect(bytes(try NotesCrypto.unwrapKeyring(changed, password: "new password 34")) == bytes(masterKey))
}

@Test func aChangedKeyringKeepsTheKeyID() throws {
    let (keyring, masterKey) = try keyringUnderTheOldPassword()
    let changed = try NotesCrypto.changePassword(keyring, currentPassword: "old password 12", newPassword: "new password 34")
    #expect(try NotesCrypto.keyringKeyID(changed) == NotesCrypto.keyID(for: masterKey))
}

@Test func aChangedKeyringCarriesTheBuildsWorkFactor() throws {
    let (keyring, _) = try keyringUnderTheOldPassword()
    let changed = try NotesCrypto.changePassword(keyring, currentPassword: "old password 12", newPassword: "new password 34")
    #expect(try JSONDecoder().decode(KeyringBlob.self, from: changed).iterations == 600_000)
}

// MARK: A locked note

private let lockedHeaderLength = 81

private let sealedRounds = 100

/// Refused unless the header still says the rounds it was sealed at: under a build that mislays the header the KDF
/// would run up to 2^32 of them.
private func sealedAt(_ rounds: Int, _ made: (blob: Data, key: LockedNoteKey)) throws -> (blob: Data, key: LockedNoteKey) {
    let named = workFactor(ofLocked: made.blob)
    try #require(named == rounds, "the sealed blob's header names \(named) rounds, not \(rounds)")
    return made
}

private func lockedNote(_ text: String = "secret") throws -> (blob: Data, key: LockedNoteKey) {
    try sealedAt(sealedRounds, NotesCrypto.makeLockedNote(text, id: noteID, password: password, iterations: sealedRounds))
}

private let lockedReaders: [(name: String, read: @Sendable (Data, LockedNoteKey) throws -> String)] = [
    ("by password", { blob, _ in try NotesCrypto.unlockLockedNote(blob, id: noteID, password: password).text }),
    ("by key", { blob, key in try NotesCrypto.openLockedNote(blob, key: key) }),
]

@Test func aLockedBlobStartsWithTheFormatsByte() throws {
    #expect(try lockedNote().blob.first == 0x02)
}

@Test func aLockedNoteRoundTripsThroughItsPassword() throws {
    let (blob, key) = try lockedNote("私人日記\n今天的天氣")
    let (text, reopened) = try NotesCrypto.unlockLockedNote(blob, id: noteID, password: password)
    #expect(text == "私人日記\n今天的天氣")
    #expect(reopened == key)
}

@Test func aLockedBlobIsToldFromANoteBlobByItsFirstByte() throws {
    #expect(NotesCrypto.isLockedNote(try lockedNote().blob))
    #expect(!NotesCrypto.isLockedNote(try NotesCrypto.encryptNote("text", id: noteID, key: NotesCrypto.generateMasterKey())))
}

@Test func aLockedNoteRefusesAWrongPassword() throws {
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unlockLockedNote(lockedNote().blob, id: noteID, password: "wrong password")
    }
}

@Test func aLockedNoteIsBoundToItsNoteID() throws {
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unlockLockedNote(lockedNote().blob, id: "0b79ec50-5555-4fbd-8654-4566b1a555", password: password)
    }
}

@Test func aLockedNotesTextIsBoundToItsNoteIDInTheFormat() throws {
    let key = try NotesCrypto.makeLockedNoteKey(id: noteID, password: password, iterations: 100)
    let blob = try NotesCrypto.sealLockedNote("text", key: key)
    let opened = try openAsTheFormatDoes(
        blob.dropFirst(lockedHeaderLength), key: key.symmetricKey, associatedData: "notes/v1/lock-note/\(noteID)")
    #expect(opened == Data("text".utf8))
}

@Test func aLockedNotesKeyWrapIsBoundToItsNoteIDInTheFormat() throws {
    let key = try NotesCrypto.makeLockedNoteKey(id: noteID, password: password, iterations: 100)
    let blob = try NotesCrypto.sealLockedNote("text", key: key)
    let wrappingKey = try NotesCrypto.deriveKey(password: Data(password.utf8), salt: blob[1..<17], iterations: 100)
    let opened = try openAsTheFormatDoes(blob[21..<81], key: wrappingKey, associatedData: "notes/v1/lock/\(noteID)")
    #expect(opened == bytes(key.symmetricKey))
}

@Test func aKeyMadeWithoutTheTextSealsATextThatOpensUnderThePassword() throws {
    let made = try NotesCrypto.makeLockedNoteKey(id: noteID, password: password, iterations: sealedRounds)
    let (blob, key) = try sealedAt(sealedRounds, (NotesCrypto.sealLockedNote("私人日記\n今天的天氣", key: made), made))
    #expect(NotesCrypto.isLockedNote(blob))
    let (text, reopened) = try NotesCrypto.unlockLockedNote(blob, id: noteID, password: password)
    #expect(text == "私人日記\n今天的天氣")
    #expect(reopened == key)
}

@Test func anEditSealedUnderAnOpenedNotesKeyOpensUnderTheSamePassword() throws {
    let (blob, _) = try lockedNote("私人日記\n今天的天氣")
    let opened = try NotesCrypto.unlockLockedNote(blob, id: noteID, password: password)
    let edited = try NotesCrypto.sealLockedNote("私人日記\n下雨了", key: opened.key)
    #expect(try NotesCrypto.openLockedNote(edited, key: opened.key) == "私人日記\n下雨了")
    #expect(try NotesCrypto.unlockLockedNote(edited, id: noteID, password: password).text == "私人日記\n下雨了")
}

@Test func anOpenThenSealUnderANewPasswordRetiresTheOldKey() throws {
    let (blob, oldKey) = try lockedNote()
    let (text, _) = try NotesCrypto.unlockLockedNote(blob, id: noteID, password: password)
    let (sealed, newKey) = try NotesCrypto.makeLockedNote(text, id: noteID, password: "new password 34", iterations: 100)
    #expect(try NotesCrypto.unlockLockedNote(sealed, id: noteID, password: "new password 34").text == "secret")
    #expect(try NotesCrypto.openLockedNote(sealed, key: newKey) == "secret")
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.openLockedNote(sealed, key: oldKey)
    }
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
        try NotesCrypto.unlockLockedNote(sealed, id: noteID, password: password)
    }
}

@Test func aLockedBlobLaysOutHeaderThenNonceCiphertextAndTag() throws {
    let (blob, _) = try lockedNote("secret")
    #expect(blob.count == lockedHeaderLength + 12 + "secret".utf8.count + 16)
}

@Test func aLockedBlobsHeaderCarriesTheWorkFactorBigEndian() throws {
    let (sealed, _) = try lockedNote()
    #expect(sealed[17..<21] == Data([0, 0, 0, 100]), "the header says \(sealed[17..<21].hexEncoded)")
    let (rewrapped, _) = try sealedAt(
        1000, NotesCrypto.makeLockedNote("secret", id: noteID, password: password, iterations: 1000))
    #expect(rewrapped[17..<21] == Data([0, 0, 0x03, 0xe8]), "the header says \(rewrapped[17..<21].hexEncoded)")
}

@Test func aLockedNoteSealedWithTheDefaultWorkFactorRecords600_000Iterations() throws {
    let (sealed, _) = try sealedAt(600_000, NotesCrypto.makeLockedNote("secret", id: noteID, password: password))
    #expect(sealed[17..<21] == Data([0x00, 0x09, 0x27, 0xc0]), "the header says \(sealed[17..<21].hexEncoded)")
}

@Test func eachSealDrawsAFreshSalt() throws {
    let (first, _) = try lockedNote()
    let (second, _) = try lockedNote()
    #expect(first[1..<17] != second[1..<17])
    #expect(first.dropFirst(lockedHeaderLength) != second.dropFirst(lockedHeaderLength))
}

@Test(arguments: lockedReaders)
func aLockedBlobShorterThanItsHeaderIsRefusedAsAnotherFormat(name: String, read: @Sendable (Data, LockedNoteKey) throws -> String)
    throws
{
    let (blob, key) = try lockedNote()
    let shortBlobs: [Data] = [Data(), blob.prefix(30), blob.prefix(lockedHeaderLength - 1)]
    for short in shortBlobs {
        #expect(throws: NotesCrypto.Error.unsupportedBlobFormat, "\(name), \(short.count) bytes") {
            try read(short, key)
        }
    }
}

@Test(arguments: lockedReaders)
func aLockedBlobOfExactlyTheHeadersLengthIsATamperedNote(name: String, read: @Sendable (Data, LockedNoteKey) throws -> String)
    throws
{
    let (blob, key) = try lockedNote()
    #expect(throws: NotesCrypto.Error.authenticationFailed, "read \(name)") {
        try read(blob.prefix(lockedHeaderLength), key)
    }
}

@Test(arguments: lockedReaders)
func aLockedBlobOfAnotherFormatIsRefusedAsThat(name: String, read: @Sendable (Data, LockedNoteKey) throws -> String) throws {
    var foreign = try lockedNote().blob
    foreign[0] = 0x03
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat, "read \(name)") {
        try read(foreign, try lockedNote().key)
    }
}
