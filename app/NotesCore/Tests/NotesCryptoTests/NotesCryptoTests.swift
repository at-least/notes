import CryptoKit
import Foundation
import NotesLog
import NotesSyncTestSupport
import Testing

@testable import NotesCrypto

private let noteID = "0b79ec50-1111-4fbd-8654-4566a6b1a111"
private let password: Password = "p 12345678"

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
  #expect(
    throws: NotesCrypto.Error.unsupportedBlobFormat(found: "the format byte 0x02", reads: "0x01")
  ) {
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
    password: "password", salt: Data("salt".utf8), iterations: 1)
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
    password: password, salt: keyring.salt, iterations: 100)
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

private let foreignFields: [(field: String, value: any Sendable, refusal: NotesCrypto.Error)] = [
  ("format", 2, .unsupportedBlobFormat(found: "a keyring of format 2", reads: "1")),
  (
    "kdf", "argon2id",
    .unsupportedBlobFormat(found: "the kdf \"argon2id\"", reads: "\"pbkdf2-sha256\"")
  ),
]

@Test(arguments: foreignFields)
func aKeyringOfAnotherFormatOrKDFIsRefusedByEveryReader(
  field: String, value: any Sendable, refusal: NotesCrypto.Error
) throws {
  let foreign = try keyringWith(field, setTo: value)
  #expect(throws: refusal) {
    try NotesCrypto.unwrapKeyring(foreign, password: password)
  }
  #expect(throws: refusal) {
    try NotesCrypto.keyringKeyID(foreign)
  }
  #expect(throws: refusal) {
    try NotesCrypto.changePassword(
      ofKeyring: foreign, currentPassword: password, newPassword: "q 12345678")
  }
}

@Test(arguments: [-1, 0, 4_294_967_296])
func aKeyringWithAWorkFactorPBKDF2CannotTakeIsRefusedNotTrapped(iterations: Int) throws {
  let damaged = try keyringWith("iterations", setTo: iterations)
  let refusal = NotesCrypto.Error.unsupportedBlobFormat(
    found: "\(iterations) rounds of PBKDF2", reads: "1 to 12000000")
  #expect(throws: refusal) {
    try NotesCrypto.unwrapKeyring(damaged, password: password)
  }
  #expect(throws: refusal) {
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
    password: password, salt: bytes[1..<17], iterations: 100)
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
  #expect(LockedNote(bytes: bytes).bytes == bytes)
  #expect(LockedNote(bytes: bytes).isOfAKnownForm)
  #expect(LockedNote(bytes: Data([0x04]) + bytes.dropFirst()).isOfAKnownForm)
}

/// The bytes behind the format byte are those of a lock that the password opens, so nothing but the form refuses it.
@Test(
  arguments: [
    (0x00, "the format byte 0x00"), (0x01, "the format byte 0x01"), (0x02, "the format byte 0x02"),
    (0x05, "the format byte 0x05"), (0xFF, "the format byte 0xFF"),
  ] as [(UInt8, LogLine)])
func aLockedNoteOfAFormThisBuildDoesNotKnowIsKeptAsItIsAndNeitherOpenedNorSealedAnew(
  form: UInt8, found: LogLine
) throws {
  let (note, key) = try locked()
  let bytes = Data([form]) + note.bytes.dropFirst()
  let later = LockedNote(bytes: bytes)
  #expect(!later.isOfAKnownForm)
  #expect(later.bytes == bytes)
  #expect(!later.isConflictCopy)
  #expect(later.asConflictCopy() == later, "a copy has other bytes")
  #expect(later.wrap == bytes)
  let master = NotesCrypto.makeMasterKey()
  let sent = try NotesCrypto.encryptLockedNote(later, id: noteID, key: master)
  #expect(try NotesCrypto.decryptLockedNote(sent, id: noteID, key: master) == later)

  let refusal = NotesCrypto.Error.unsupportedBlobFormat(found: found, reads: "0x03 or 0x04")
  #expect(throws: refusal) { try NotesCrypto.unlockLockedNote(later, password: password) }
  #expect(throws: refusal) { try NotesCrypto.makeLockedNoteKey(password: "n", toReseal: later) }
  #expect(throws: refusal) { try NotesCrypto.text(of: later, under: key) }
}

@Test func anEnvelopeThatHoldsNoByteIsNoLockedNote() throws {
  let master = NotesCrypto.makeMasterKey()
  let sent = try NotesCrypto.encryptLockedNote(
    LockedNote(bytes: Data()), id: noteID, key: master)
  #expect(
    throws: NotesCrypto.Error.unsupportedBlobFormat(found: "no byte", reads: "a locked note")
  ) {
    try NotesCrypto.decryptLockedNote(sent, id: noteID, key: master)
  }
}

@Test func aLockedNotesTextIsReadUnderItsOwnKeyAndUnderNoOther() throws {
  let (note, key) = try locked()
  #expect(try NotesCrypto.text(of: note, under: key) == "secret")
  #expect(try NotesCrypto.text(of: note.asConflictCopy(), under: key) == "secret")
  #expect(throws: NotesCrypto.Error.authenticationFailed) {
    try NotesCrypto.text(of: note, under: locked().key)
  }
}

@Test func aLockedNoteShorterThanItsHeaderIsOfAnotherFormatAndOneOfTheHeaderAloneIsTampered()
  throws
{
  let bytes = try locked().note.bytes
  for length in [1, 30, lockedHeaderLength - 1] {
    #expect(
      throws: NotesCrypto.Error.unsupportedBlobFormat(
        found: "a locked note of \(length) bytes", reads: "81 bytes or more"), "\(length) bytes"
    ) {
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
  #expect(LockedNote(bytes: copy.bytes) == copy)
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
  #expect(
    throws: NotesCrypto.Error.unsupportedBlobFormat(found: "the format byte 0x01", reads: "0x02")
  ) {
    try NotesCrypto.decryptLockedNote(text, id: noteID, key: key)
  }
  #expect(
    throws: NotesCrypto.Error.unsupportedBlobFormat(found: "the format byte 0x02", reads: "0x01")
  ) {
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

// MARK: A password's one form

/// One password as two keyboards give it: "é" and "각" as one character each, and as their parts.
private let composedPassword = "Caf\u{E9} \u{AC01} 1234"
private let decomposedPassword = "Cafe\u{301} \u{1100}\u{1161}\u{11A8} 1234"

/// One password with a letter of two accents, in each of the five ways that "ệ" is written: whole, with the one accent or
/// the other apart, and with both apart in either order.
private let passwordsWithTwoAccents = [
  "\u{1EC7}", "\u{1EB9}\u{302}", "\u{EA}\u{323}", "e\u{323}\u{302}", "e\u{302}\u{323}",
].map { "Vi\($0)t 1234" }

/// Each way that a password is made against each other way that the same one is typed.
private let samePasswords: [(made: String, typed: String)] =
  [[composedPassword, decomposedPassword], passwordsWithTwoAccents].flatMap { spellings in
    spellings.indices.flatMap { made in
      spellings.indices.filter { $0 != made }.map { (spellings[made], spellings[$0]) }
    }
  }

@Test(arguments: samePasswords)
func aKeyringOpensUnderItsPasswordHoweverItsAccentsWereTyped(made: String, typed: String) throws {
  let masterKey = NotesCrypto.makeMasterKey()
  let keyring = try NotesCrypto.makeKeyring(
    masterKey: masterKey, password: Password(made), iterations: 100)
  #expect(
    bytes(try NotesCrypto.unwrapKeyring(keyring, password: Password(typed))) == bytes(masterKey))
}

@Test(arguments: samePasswords)
func aLockedNoteOpensUnderItsPasswordHoweverItsAccentsWereTyped(made: String, typed: String) throws
{
  let key = try NotesCrypto.makeLockedNoteKey(
    password: Password(made), form: .note, iterations: 100)
  let note = try NotesCrypto.sealLockedNote("secret", key: key)
  #expect(try NotesCrypto.unlockLockedNote(note, password: Password(typed)).text == "secret")
}

/// The answers were reckoned outside this code, by Python's `hashlib.pbkdf2_hmac` over the UTF-8 of the password in
/// Unicode's form C. Another answer is another form: no keyring and no locked note made before it opens again.
@Test func aPasswordsKeyIsThatOfItsFormCAndNeverAnother() throws {
  for (passwords, answer) in [
    (
      [composedPassword, decomposedPassword],
      "7208346513c49c719d99919f3f2f50333618759565ee087bab2627b44d0b8773"
    ),
    (passwordsWithTwoAccents, "dec1dce21390395bd5a3c2be0e930fc5d2cf03b9c1cb07ffc3bad9068cfce55f"),
  ] {
    for password in passwords {
      let key = try NotesCrypto.deriveKey(
        password: Password(password), salt: Data(0..<16), iterations: 1000)
      #expect(bytes(key).hexEncoded == answer, "\(password.unicodeScalars.map(\.value))")
    }
  }
}

@Test func nothingButTheFormOfAPasswordIsChangedForItsKey() throws {
  func key(_ password: String) throws -> Data {
    bytes(
      try NotesCrypto.deriveKey(
        password: Password(password), salt: Data(0..<16), iterations: 1))
  }
  // A space at either end, a capital, a ligature and a full-width letter, which other forms than C would take away
  for (one, other) in [
    ("pass", " pass"), ("pass", "pass "), ("pass", "Pass"), ("\u{FB01}t", "fit"), ("\u{FF41}", "a"),
  ] {
    #expect(try key(one) != key(other), "\(one) and \(other)")
  }
}

/// The app compares passwords by `==`, so two that it takes for one have to give one key, and two of one key to be one
/// for it.
@Test func whatSwiftTakesForOnePasswordGivesOneKeysBytes() {
  var unlike: [String] = []
  for number: UInt32 in 1...0x10FFFF {
    guard let scalar = Unicode.Scalar(number) else { continue }
    let whole = String(scalar)
    let inParts = whole.decomposedStringWithCanonicalMapping
    guard !whole.utf8.elementsEqual(inParts.utf8) else { continue }
    let (one, other) = (Password(whole), Password(inParts))
    let isOneKey = NotesCrypto.bytes(ofPassword: one) == NotesCrypto.bytes(ofPassword: other)
    if one != other || !isOneKey {
      unlike.append(String(number, radix: 16))
    }
  }
  #expect(unlike == [])
}

// MARK: What a form that is not read says

private func unreadForm(_ work: () throws -> Any) -> NotesCrypto.Error? {
  do {
    _ = try work()
    return nil
  } catch {
    return error as? NotesCrypto.Error
  }
}

/// Up to 20 times this build's own count is read. Above it a derivation would hold a processor for minutes, and nothing can
/// end it: this test ends at once where it is refused before.
@Test(arguments: [12_000_001, 4_294_967_295])
func aCountOfRoundsFarAboveThisBuildsIsRefusedBeforeTheDerivation(rounds: Int) throws {
  let refusal = NotesCrypto.Error.unsupportedBlobFormat(
    found: "\(rounds) rounds of PBKDF2", reads: "1 to 12000000")
  let keyring = try keyringWith("iterations", setTo: rounds)
  #expect(unreadForm { try NotesCrypto.unwrapKeyring(keyring, password: password) } == refusal)

  var bytes = try locked().note.bytes
  let count = withUnsafeBytes(of: UInt32(rounds).bigEndian) { unsafe Data($0) }
  bytes.replaceSubrange(17..<21, with: count)
  let note = LockedNote(bytes: bytes)
  #expect(unreadForm { try NotesCrypto.unlockLockedNote(note, password: password) } == refusal)
}

@Test func theLargestCountOfRoundsThatIsReadIsTakenToTheDerivation() throws {
  let keyring = try keyringWith("iterations", setTo: 12_000_000)
  #expect(
    unreadForm { try NotesCrypto.unwrapKeyring(keyring, password: password) }
      == .authenticationFailed)
}

@Test func aRefusedFormSaysWhatWasFoundAndWhatThisBuildReads() throws {
  let key = NotesCrypto.makeMasterKey()
  let device = try locked().note.bytes
  func found(_ found: LogLine, _ reads: LogLine, _ work: () throws -> Any) {
    #expect(unreadForm(work) == .unsupportedBlobFormat(found: found, reads: reads))
  }
  found("the format byte 0x05", "0x01") {
    try NotesCrypto.decryptNote(Data([5, 1]), id: noteID, key: key)
  }
  found("no byte", "0x01") { try NotesCrypto.decryptNote(Data(), id: noteID, key: key) }
  found("the format byte 0x01", "0x02") {
    try NotesCrypto.decryptLockedNote(Data([1, 1]), id: noteID, key: key)
  }
  found("the format byte 0xAB", "0x03 or 0x04") {
    try NotesCrypto.unlockLockedNote(LockedNote(bytes: Data([0xAB])), password: password)
  }
  found("a locked note of 30 bytes", "81 bytes or more") {
    try NotesCrypto.unlockLockedNote(LockedNote(bytes: device.prefix(30)), password: password)
  }
  let fields: LogLine = "a JSON object of format, keyID, kdf, iterations, salt and sealed"
  found("a keyring that is no JSON object", fields) {
    try NotesCrypto.keyringKeyID(Data("damaged".utf8))
  }
  found("a keyring without format", fields) { try NotesCrypto.keyringKeyID(Data("{}".utf8)) }
  found("a keyring whose iterations is of another kind", fields) {
    try NotesCrypto.keyringKeyID(keyringWith("iterations", setTo: "many"))
  }
  found("a keyring whose salt is of another kind", fields) {
    try NotesCrypto.keyringKeyID(keyringWith("salt", setTo: "~"))
  }
  found("a keyring of format 2", "1") {
    try NotesCrypto.keyringKeyID(keyringWith("format", setTo: 2))
  }
  found("the kdf \"argon2id\"", "\"pbkdf2-sha256\"") {
    try NotesCrypto.keyringKeyID(keyringWith("kdf", setTo: "argon2id"))
  }
  let noName: [(kdf: String, said: LogLine)] = [
    (String(repeating: "k", count: 41), "the kdf a text of 41 bytes that is no KDF's name"),
    ("Scrypt", "the kdf a text of 6 bytes that is no KDF's name"),
    ("", "the kdf a text of 0 bytes that is no KDF's name"),
  ]
  for (kdf, said) in noName {
    found(said, "\"pbkdf2-sha256\"") {
      try NotesCrypto.keyringKeyID(keyringWith("kdf", setTo: kdf))
    }
  }
}

/// The names in it are hashed as it is decoded, which takes the square of the length of a run of accents.
@Test func aKeyringLongerThanAnyThisBuildMakesIsRefusedUndecoded() throws {
  let long = Data("{\"\(String(repeating: "\u{301}\u{316}", count: 256 * 1024))\":1}".utf8)
  let began = ContinuousClock.now
  #expect(
    unreadForm { try NotesCrypto.keyringKeyID(long) }
      == .unsupportedBlobFormat(
        found: "a keyring of \(long.count) bytes", reads: "at most 4096 bytes"))
  #expect(ContinuousClock.now - began < .seconds(5), "it was decoded, which takes a minute or more")
}
