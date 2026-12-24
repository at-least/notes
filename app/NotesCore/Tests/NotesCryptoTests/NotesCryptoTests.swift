import CryptoKit
import Foundation
import Testing

@testable import NotesCrypto

private let noteID = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
private let password = "p 12345678"

private func bytes(_ key: SymmetricKey) -> Data {
  NotesCrypto.bytes(of: key)
}

private func openAsTheFormatDoes(_ box: Data, key: SymmetricKey, associatedData: String) throws
  -> Data
{
  let sealed = try AES.GCM.SealedBox(
    nonce: AES.GCM.Nonce(data: box.prefix(12)), ciphertext: box.dropFirst(12).dropLast(16),
    tag: box.suffix(16))
  return try AES.GCM.open(sealed, using: key, authenticating: Data(associatedData.utf8))
}

private func keyringWith(_ field: String, setTo value: any Sendable) throws -> Data {
  let made = try NotesCrypto.makeKeyring(
    masterKey: NotesCrypto.makeMasterKey(), password: password, iterations: 100)
  var json = try #require(try JSONSerialization.jsonObject(with: made) as? [String: Any])
  json[field] = value
  return try JSONSerialization.data(withJSONObject: json)
}

@Test func aNoteBlobStartsWithTheFormatsByte() throws {
  let blob = try NotesCrypto.encryptNote("text", id: noteID, key: NotesCrypto.makeMasterKey())
  #expect(blob.first == 0x01)
}

@Test func aNoteRoundTripsThroughTheMasterKey() throws {
  let key = NotesCrypto.makeMasterKey()
  let blob = try NotesCrypto.encryptNote("# 購物清單\n牛奶", id: noteID, key: key)
  #expect(try NotesCrypto.decryptNote(blob, id: noteID, key: key) == "# 購物清單\n牛奶")
}

@Test func aNoteBlobRefusesAnotherMasterKey() throws {
  let blob = try NotesCrypto.encryptNote("text", id: noteID, key: NotesCrypto.makeMasterKey())
  #expect(throws: NotesCrypto.Error.authenticationFailed) {
    try NotesCrypto.decryptNote(blob, id: noteID, key: NotesCrypto.makeMasterKey())
  }
}

@Test func aNoteBlobIsBoundToItsNoteID() throws {
  let key = NotesCrypto.makeMasterKey()
  let blob = try NotesCrypto.encryptNote("text", id: noteID, key: key)
  #expect(throws: NotesCrypto.Error.authenticationFailed) {
    try NotesCrypto.decryptNote(blob, id: "0b79ec50-2222-4fbd-8654-4566b1a222", key: key)
  }
}

@Test func aNoteBlobOfAnotherFormatIsRefusedAsThat() throws {
  let key = NotesCrypto.makeMasterKey()
  var blob = try NotesCrypto.encryptNote("text", id: noteID, key: key)
  blob[0] = 0x02
  #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
    try NotesCrypto.decryptNote(blob, id: noteID, key: key)
  }
}

@Test func aSealedNoteCarriesTheFormatsAssociatedData() throws {
  let key = NotesCrypto.makeMasterKey()
  let blob = try NotesCrypto.encryptNote("text", id: noteID, key: key)
  let opened = try openAsTheFormatDoes(
    blob.dropFirst(), key: key, associatedData: "notes/v1/note/\(noteID)")
  #expect(opened == Data("text".utf8))
}

@Test func aGeneratedMasterKeyIs256Bits() {
  #expect(NotesCrypto.makeMasterKey().bitCount == 256)
}

@Test func aKeyIDIsTheDomainPrefixedSHA256OfTheKey() {
  let key = SymmetricKey(data: Data(repeating: 0xab, count: 32))
  #expect(NotesCrypto.keyID(for: key) == "58a39b444f881d51")
}

@Test func aDerivedKeyIsPBKDF2HMACSHA256Of256Bits() throws {
  let key = try NotesCrypto.deriveKey(
    password: Data("password".utf8), salt: Data("salt".utf8), iterations: 1)
  #expect(key.bitCount == 256)
  #expect(
    bytes(key).hexEncoded == "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
}

@Test func aKeyringUnwrapsToTheMasterKeyUnderItsPassword() throws {
  let masterKey = NotesCrypto.makeMasterKey()
  let keyring = try NotesCrypto.makeKeyring(
    masterKey: masterKey, password: password, iterations: 1000)
  #expect(bytes(try NotesCrypto.unwrapKeyring(keyring, password: password)) == bytes(masterKey))
}

@Test func aKeyringRefusesAWrongPassword() throws {
  let keyring = try NotesCrypto.makeKeyring(
    masterKey: NotesCrypto.makeMasterKey(), password: password, iterations: 100)
  #expect(throws: NotesCrypto.Error.authenticationFailed) {
    try NotesCrypto.unwrapKeyring(keyring, password: "wrong password")
  }
}

@Test func aKeyringWrapIsBoundToTheFormatsOwnDomain() throws {
  let masterKey = NotesCrypto.makeMasterKey()
  let keyring = try JSONDecoder().decode(
    KeyringBlob.self,
    from: NotesCrypto.makeKeyring(masterKey: masterKey, password: password, iterations: 100))
  let wrappingKey = try NotesCrypto.deriveKey(
    password: Data(password.utf8), salt: keyring.salt, iterations: 100)
  let opened = try openAsTheFormatDoes(
    keyring.sealed, key: wrappingKey, associatedData: "notes/v1/keyring/password")
  #expect(opened == bytes(masterKey))
}

@Test func aKeyringWrapDrawsAFreshSixteenByteSalt() throws {
  let masterKey = NotesCrypto.makeMasterKey()
  let salts = try (1...2).map { _ in
    try JSONDecoder().decode(
      KeyringBlob.self,
      from: NotesCrypto.makeKeyring(masterKey: masterKey, password: password, iterations: 100)
    ).salt
  }
  #expect(salts.allSatisfy { $0.count == 16 }, "salts of \(salts.map(\.count)) bytes")
  #expect(salts[0] != salts[1])
}

@Test func aKeyringSealedWithTheDefaultWorkFactorRecords600_000Iterations() throws {
  let keyring = try NotesCrypto.makeKeyring(
    masterKey: NotesCrypto.makeMasterKey(), password: password)
  #expect(try JSONDecoder().decode(KeyringBlob.self, from: keyring).iterations == 600_000)
}

@Test func aKeyringThisBuildWritesNamesItsFormatAndKDF() throws {
  let keyring = try NotesCrypto.makeKeyring(
    masterKey: NotesCrypto.makeMasterKey(), password: password)
  let record = try JSONDecoder().decode(KeyringBlob.self, from: keyring)
  #expect(record.format == 1)
  #expect(record.kdf == "pbkdf2-sha256")
}

private let foreignFields: [(field: String, value: any Sendable)] = [
  ("format", 2), ("kdf", "argon2id"),
]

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
    try NotesCrypto.changePassword(
      ofKeyring: foreign, currentPassword: password, newPassword: "q 12345678")
  }
}

@Test(arguments: [-1, 0, 4_294_967_296])
func aKeyringWithAWorkFactorPBKDF2CannotTakeIsRefusedNotTrapped(iterations: Int) throws {
  let damaged = try keyringWith("iterations", setTo: iterations)
  #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
    try NotesCrypto.unwrapKeyring(damaged, password: password)
  }
  #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
    try NotesCrypto.changePassword(
      ofKeyring: damaged, currentPassword: password, newPassword: "q 12345678")
  }
}

private func keyringUnderTheOldPassword() throws -> (keyring: Data, masterKey: SymmetricKey) {
  let masterKey = NotesCrypto.makeMasterKey()
  return (
    try NotesCrypto.makeKeyring(masterKey: masterKey, password: "old password 12", iterations: 100),
    masterKey
  )
}

@Test func aChangedKeyringUnwrapsToTheSameMasterKeyUnderTheNewPassword() throws {
  let (keyring, masterKey) = try keyringUnderTheOldPassword()
  let changed = try NotesCrypto.changePassword(
    ofKeyring: keyring, currentPassword: "old password 12", newPassword: "new password 34")
  #expect(
    bytes(try NotesCrypto.unwrapKeyring(changed, password: "new password 34")) == bytes(masterKey))
}

@Test func aChangedKeyringKeepsTheKeyID() throws {
  let (keyring, masterKey) = try keyringUnderTheOldPassword()
  let changed = try NotesCrypto.changePassword(
    ofKeyring: keyring, currentPassword: "old password 12", newPassword: "new password 34")
  #expect(try NotesCrypto.keyringKeyID(changed) == NotesCrypto.keyID(for: masterKey))
}

@Test func aChangedKeyringCarriesTheBuildsWorkFactor() throws {
  let (keyring, _) = try keyringUnderTheOldPassword()
  let changed = try NotesCrypto.changePassword(
    ofKeyring: keyring, currentPassword: "old password 12", newPassword: "new password 34")
  #expect(try JSONDecoder().decode(KeyringBlob.self, from: changed).iterations == 600_000)
}

/// The format byte, the salt, the iteration count and the wrapped key.
private let lockedHeaderLength = 81

private func locked(_ text: String = "secret", as form: LockedNote.Form = .note) throws -> (
  note: LockedNote, key: LockedNoteKey
) {
  let key = try NotesCrypto.makeLockedNoteKey(password: password, form: form, iterations: 100)
  return (try NotesCrypto.sealLockedNote(text, key: key), key)
}

@Test func aLockedNoteRoundTripsThroughItsPassword() throws {
  let (note, key) = try locked("私人日記\n今天的天氣")
  let (text, reopened) = try NotesCrypto.unlockLockedNote(note, password: password)
  #expect(text == "私人日記\n今天的天氣")
  #expect(reopened == key)
}

@Test func aLockedNoteRefusesAWrongPassword() throws {
  #expect(throws: NotesCrypto.Error.authenticationFailed) {
    try NotesCrypto.unlockLockedNote(locked().note, password: "wrong password")
  }
}

/// The two boxes of the bytes a device keeps, opened by the format's words alone.
@Test func aLockedNotesKeyIsWrappedUnderThePasswordAndItsTextSealedUnderTheKey() throws {
  let (note, key) = try locked("text")
  let bytes = note.bytes
  let wrappingKey = try NotesCrypto.deriveKey(
    password: Data(password.utf8), salt: bytes[1..<17], iterations: 100)
  #expect(
    try openAsTheFormatDoes(
      bytes[21..<81], key: wrappingKey, associatedData: "notes/v1/locked/key")
      == NotesCrypto.bytes(of: key.symmetricKey))
  #expect(
    try openAsTheFormatDoes(
      bytes.dropFirst(lockedHeaderLength), key: key.symmetricKey,
      associatedData: "notes/v1/locked/text") == Data("text".utf8))
}

@Test func anEditSealedUnderAnOpenedNotesKeyOpensUnderTheSamePassword() throws {
  let opened = try NotesCrypto.unlockLockedNote(locked("今天的天氣").note, password: password)
  let edited = try NotesCrypto.sealLockedNote("下雨了", key: opened.key)
  #expect(try NotesCrypto.unlockLockedNote(edited, password: password).text == "下雨了")
}

@Test func aNoteSealedUnderANewPasswordOpensUnderThatOneAlone() throws {
  let resealed = try NotesCrypto.sealLockedNote(
    "secret",
    key: NotesCrypto.makeLockedNoteKey(password: "new password 34", toReseal: locked().note))
  #expect(
    try NotesCrypto.unlockLockedNote(resealed, password: "new password 34").text == "secret")
  #expect(throws: NotesCrypto.Error.authenticationFailed) {
    try NotesCrypto.unlockLockedNote(resealed, password: password)
  }
}

@Test func aLockedNotesHeaderCarriesTheWorkFactorBigEndian() throws {
  let bytes = try locked().note.bytes
  #expect(bytes[17..<21] == Data([0, 0, 0, 100]))
  let atTheDefault = try NotesCrypto.sealLockedNote(
    "secret", key: NotesCrypto.makeLockedNoteKey(password: password)
  ).bytes
  #expect(atTheDefault[17..<21] == Data([0x00, 0x09, 0x27, 0xc0]), "600,000")
}

@Test func eachSealDrawsAFreshSalt() throws {
  let (first, second) = (try locked().note.bytes, try locked().note.bytes)
  #expect(first[1..<17] != second[1..<17])
  #expect(first.dropFirst(lockedHeaderLength) != second.dropFirst(lockedHeaderLength))
}

@Test func theBytesOfALockedNoteAreTakenByTheirFormatByte() throws {
  let bytes = try locked().note.bytes
  #expect(bytes.first == 0x03)
  #expect(try LockedNote(bytes: bytes).bytes == bytes)
  for foreign: UInt8 in [0x00, 0x01, 0x02, 0x05] {
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
      try LockedNote(bytes: Data([foreign]) + bytes.dropFirst())
    }
  }
  #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) { try LockedNote(bytes: Data()) }
}

@Test func aLockedNoteShorterThanItsHeaderIsOfAnotherFormatAndOneOfTheHeaderAloneIsTampered()
  throws
{
  let bytes = try locked().note.bytes
  for length in [1, 30, lockedHeaderLength - 1] {
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat, "\(length) bytes") {
      try NotesCrypto.unlockLockedNote(
        LockedNote(bytes: bytes.prefix(length)), password: password)
    }
  }
  #expect(throws: NotesCrypto.Error.authenticationFailed) {
    try NotesCrypto.unlockLockedNote(
      LockedNote(bytes: bytes.prefix(lockedHeaderLength)), password: password)
  }
}

@Test func aConflictCopyIsTheSameLockUnderAFormatByteOfItsOwn() throws {
  let (note, _) = try locked()
  let copy = note.asConflictCopy()
  #expect(!note.isConflictCopy)
  #expect(copy.isConflictCopy)
  #expect(copy.bytes.first == 0x04)
  #expect(copy.bytes.dropFirst() == note.bytes.dropFirst())
  #expect(copy.asConflictCopy() == copy)
  #expect(try NotesCrypto.unlockLockedNote(copy, password: password).text == "secret")
  #expect(try LockedNote(bytes: copy.bytes) == copy)
}

@Test func anEditAndANewPasswordOfAConflictCopyLeaveItOne() throws {
  let copy = try locked().note.asConflictCopy()
  let opened = try NotesCrypto.unlockLockedNote(copy, password: password)
  #expect(try NotesCrypto.sealLockedNote("typed on", key: opened.key).isConflictCopy)
  let underANewPassword = try NotesCrypto.makeLockedNoteKey(
    password: "new password 34", toReseal: copy)
  #expect(try NotesCrypto.sealLockedNote("secret", key: underANewPassword).isConflictCopy)
}

/// The app names a note that a password change left by its wrap.
@Test func anEditAndAConflictCopyKeepTheWrapAndANewPasswordMakesAnother() throws {
  let (note, _) = try locked()
  let opened = try NotesCrypto.unlockLockedNote(note, password: password)
  #expect(try NotesCrypto.sealLockedNote("typed on", key: opened.key).wrap == note.wrap)
  #expect(note.asConflictCopy().wrap == note.wrap)
  for next in ["new password 34", password] {
    let key = try NotesCrypto.makeLockedNoteKey(password: next, toReseal: note)
    #expect(try NotesCrypto.sealLockedNote("secret", key: key).wrap != note.wrap)
  }
}

@Test func aLockedNoteGoesOnTheWireUnderTheMasterKeyBoundToItsID() throws {
  let key = NotesCrypto.makeMasterKey()
  let (note, _) = try locked()
  let blob = try NotesCrypto.encryptLockedNote(note, id: noteID, key: key)

  #expect(blob.first == 0x02)
  #expect(NotesCrypto.isLockedNote(blob))
  #expect(
    try openAsTheFormatDoes(
      blob.dropFirst(), key: key, associatedData: "notes/v1/locked-note/\(noteID)") == note.bytes)
  #expect(try NotesCrypto.decryptLockedNote(blob, id: noteID, key: key) == note)
  #expect(throws: NotesCrypto.Error.authenticationFailed) {
    try NotesCrypto.decryptLockedNote(blob, id: "0b79ec50-5555-4fbd-8654-4566b1a555", key: key)
  }
  #expect(throws: NotesCrypto.Error.authenticationFailed) {
    try NotesCrypto.decryptLockedNote(blob, id: noteID, key: NotesCrypto.makeMasterKey())
  }
}

@Test func aBlobOfTheOtherKindIsNeitherATextNorALock() throws {
  let key = NotesCrypto.makeMasterKey()
  let text = try NotesCrypto.encryptNote("text", id: noteID, key: key)
  let lock = try NotesCrypto.encryptLockedNote(locked().note, id: noteID, key: key)
  #expect(!NotesCrypto.isLockedNote(text))
  #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
    try NotesCrypto.decryptLockedNote(text, id: noteID, key: key)
  }
  #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
    try NotesCrypto.decryptNote(lock, id: noteID, key: key)
  }
  // The format byte is outside the box, and the authenticated data tells the kinds apart
  #expect(throws: NotesCrypto.Error.authenticationFailed) {
    try NotesCrypto.decryptNote(Data([0x01]) + lock.dropFirst(), id: noteID, key: key)
  }
  #expect(throws: NotesCrypto.Error.authenticationFailed) {
    try NotesCrypto.decryptLockedNote(Data([0x02]) + text.dropFirst(), id: noteID, key: key)
  }
}
