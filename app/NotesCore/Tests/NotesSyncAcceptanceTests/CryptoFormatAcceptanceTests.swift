// The goldens are bytes sealed once by the build that wrote each format: a round trip through today's encoder
// and decoder would pass a change made to both. They are of the forms of the first release (2026-12): what one of them
// holds, every later build must still open.
import CryptoKit
import Foundation
import NotesCrypto
import NotesLog
import NotesSyncTestSupport
import Testing

private let fixtureKey = SymmetricKey(data: Data((0..<32).map(UInt8.init)))

private let fixtureID = "0b79ec50-1111-4fbd-8654-4566a6b1a111"

private let fixturePassword: Password = "fixture password 12"

/// The keyring as the format writer stored it, its names written out: a change to a stored name fails here.
private let fixtureKeyring = #"""
  {"format":1,"iterations":600000,"kdf":"pbkdf2-sha256","keyID":"98b37657d3248e3d","salt":"KpCwm+lzFkcNyNB9pJagLg==","sealed":"avMxp3p9QN8R43IMnJusMHZnbUlzk7jdvm48fRxkoMlqCxkjq9sIrvCmGn7x11FQuk5Ht32UkOHDuIa1"}
  """#

private func fixtureBytes(_ base64: String) throws -> Data {
  try #require(Data(base64Encoded: base64), "the fixture literal is not base64")
}

@Test func aNoteBlobSealedByTheFormatWriterStillOpens() throws {
  let blob = try fixtureBytes(
    "AYOKxdqcPWnB5rml4sr/3Ig5fCMn8K51HEgowt07fGu+BYWVmhjs8CWJMPuI/aHuqnVJqA9ftro2jA==")
  #expect(
    try NotesCrypto.decryptNote(blob, id: fixtureID, key: fixtureKey)
      == "fixture note text\nsecond line")
  #expect(throws: NotesCrypto.Error.self) {
    try NotesCrypto.decryptNote(blob, id: testID(), key: fixtureKey)
  }
  #expect(!NotesCrypto.isLockedNote(blob))
}

@Test func aLockedNoteSealedByTheFormatWriterStillOpens() throws {
  let blob = try fixtureBytes(
    "Agt2u+EgAhVne65ku8pDSPR10XPxNGi41FWEKQ4mWizxDP7Ks0dcwSsfhFUDZH2G3Mv7IO7eI3VCvaUXGFhMHQ9+GmQAM7ZxyPLiBH5A2aAb0ypWJK4Th+mIZCE0Y+AG/c+1YZsWi+bR2vA0BsbOwmXrZeGZtNjmYsetCQYtjfGv11cPEH0BjFAkCFSLevYiJwErby8i7F7ULkU+NA=="
  )
  #expect(NotesCrypto.isLockedNote(blob))
  let locked = try NotesCrypto.decryptLockedNote(blob, id: fixtureID, key: fixtureKey)
  #expect(throws: NotesCrypto.Error.self) {
    try NotesCrypto.decryptLockedNote(blob, id: testID(), key: fixtureKey)
  }
  #expect(!locked.isConflictCopy)
  let opened = try NotesCrypto.unlockLockedNote(locked, password: fixturePassword)
  #expect(opened.text == "locked fixture text")
  #expect(throws: NotesCrypto.Error.self) {
    try NotesCrypto.unlockLockedNote(locked, password: "another password 12")
  }
  let edited = try NotesCrypto.sealLockedNote("edited", key: opened.key)
  #expect(
    try NotesCrypto.unlockLockedNote(edited, password: fixturePassword).text == "edited")
}

@Test func aLockedConflictCopySealedByTheFormatWriterStillOpensAsOne() throws {
  let blob = try fixtureBytes(
    "AgiY1rPa5QowxVLsKM2tgX/5gTqbMKhYUqg0C7tcpurJEhdLaLWyAc6yTMAW4iCYCSadZ7lA/q4FGbs8qUTF1acBchYevybpXFhtr92/5zW7UyaJhWo1curoixkBm/1I4bTBcHjAkcp5DD65+C2mqn4Phc3Phsv+mXORKumnmn7/IeOTbH4igE0CqQKsOMzB0p8kGTVSZgJvfq2WgQ=="
  )
  let locked = try NotesCrypto.decryptLockedNote(blob, id: fixtureID, key: fixtureKey)
  #expect(locked.isConflictCopy)
  #expect(
    try NotesCrypto.unlockLockedNote(locked, password: fixturePassword).text
      == "locked fixture text")
}

/// The store's column holds these bytes: a later build is to open the notes that are locked on a device.
@Test func theBytesOfALockedNoteThatTheFormatWriterStoredStillOpen() throws {
  let locked = try LockedNote(
    bytes: fixtureBytes(
      "AyIFZjVmeKi75Im5C2SITN8ACSfAirLg/fqe9SRuaumlnQDMxK4Y/C51hdyRz9cPMLRsCvZId/Zb9czvqZDM+HGldHCn9rxRGb0ragryBi19T/fnpkgSMoUjYc5yXkDyWKVsA2EVhMepbvPtjru5WGIVrAgJ7IsCrovC/3cybsU="
    ))
  #expect(
    try NotesCrypto.unlockLockedNote(locked, password: fixturePassword).text
      == "locked fixture text")
}

@Test func aKeyringSealedByTheFormatWriterStillUnwraps() throws {
  let keyring = Data(fixtureKeyring.utf8)
  #expect(NotesCrypto.keyID(for: fixtureKey) == "98b37657d3248e3d")
  #expect(try NotesCrypto.keyringKeyID(keyring) == "98b37657d3248e3d")
  let unwrapped = try NotesCrypto.unwrapKeyring(keyring, password: fixturePassword)
  #expect(NotesCrypto.bytes(of: unwrapped) == NotesCrypto.bytes(of: fixtureKey))
  #expect(throws: NotesCrypto.Error.self) {
    try NotesCrypto.unwrapKeyring(keyring, password: "another password 12")
  }
}

@Test func unwrapReadsTheWorkFactorFromTheBlob() throws {
  let key = NotesCrypto.makeMasterKey()
  let sealed = try makeKeyringData(key: key, password: "old password 12")
  let keyID = try NotesCrypto.keyringKeyID(sealed)
  #expect(NotesCrypto.keyID(for: key) == keyID)
  #expect(
    NotesCrypto.bytes(of: try NotesCrypto.unwrapKeyring(sealed, password: "old password 12"))
      == NotesCrypto.bytes(of: key))
}

@Test func changePasswordKeepsTheKeyAndDropsTheOldPassword() throws {
  let key = NotesCrypto.makeMasterKey()
  let sealed = try makeKeyringData(key: key, password: "old password 12")
  let keyID = try NotesCrypto.keyringKeyID(sealed)
  let changed = try NotesCrypto.changePassword(
    ofKeyring: sealed, currentPassword: "old password 12", newPassword: "new password 12")
  #expect(try NotesCrypto.keyringKeyID(changed) == keyID)
  #expect(
    NotesCrypto.bytes(of: try NotesCrypto.unwrapKeyring(changed, password: "new password 12"))
      == NotesCrypto.bytes(of: key))
  #expect(throws: NotesCrypto.Error.self) {
    try NotesCrypto.unwrapKeyring(changed, password: "old password 12")
  }
  #expect(throws: NotesCrypto.Error.self) {
    try NotesCrypto.changePassword(
      ofKeyring: sealed, currentPassword: "wrong password 12", newPassword: "new password 12")
  }
}

@Test func aKeyringOfAnotherFormatIsRefused() throws {
  let keyring = Data(fixtureKeyring.utf8)
  var keyringFields = try #require(
    JSONSerialization.jsonObject(with: keyring) as? [String: Any],
    "the keyring golden is a JSON object")
  #expect(keyringFields["format"] as? Int == 1)

  keyringFields["format"] = 2
  let formatTwo = try JSONSerialization.data(withJSONObject: keyringFields)
  let two = NotesCrypto.Error.unsupportedBlobFormat(found: "a keyring of format 2", reads: "1")
  #expect(throws: two) {
    try NotesCrypto.unwrapKeyring(formatTwo, password: fixturePassword)
  }
  #expect(throws: two) {
    try NotesCrypto.keyringKeyID(formatTwo)
  }

  keyringFields["format"] = nil
  let formatMissing = try JSONSerialization.data(withJSONObject: keyringFields)
  let missing = NotesCrypto.Error.unsupportedBlobFormat(
    found: "a keyring without format",
    reads: "a JSON object of format, keyID, kdf, iterations, salt and sealed")
  #expect(throws: missing) {
    try NotesCrypto.unwrapKeyring(formatMissing, password: fixturePassword)
  }
  #expect(throws: missing) {
    try NotesCrypto.keyringKeyID(formatMissing)
  }
}

@Test func aNoteBlobThatStartsWithAnotherFormatsByteIsRefusedAsThat() throws {
  let key = NotesCrypto.makeMasterKey()
  let sealed = try NotesCrypto.encryptNote("plain", id: fixtureID, key: key)

  #expect(
    throws: NotesCrypto.Error.unsupportedBlobFormat(found: "the format byte 0x00", reads: "0x01")
  ) {
    try NotesCrypto.decryptNote(Data([0x00]) + sealed.dropFirst(), id: fixtureID, key: key)
  }
  #expect(try NotesCrypto.decryptNote(sealed, id: fixtureID, key: key) == "plain")
}

@Test func aKeyringWhoseIterationCountPBKDF2CannotTakeIsRefusedAsAnotherFormat() throws {
  let key = NotesCrypto.makeMasterKey()
  let sealed = try makeKeyringData(key: key, password: "password 12")
  var fields = try #require(
    try JSONSerialization.jsonObject(with: sealed) as? [String: Any], "the keyring is a JSON object"
  )

  for count in [0, -1, 4_294_967_297] {
    fields["iterations"] = count
    let damaged = try JSONSerialization.data(withJSONObject: fields)
    #expect(
      throws: NotesCrypto.Error.unsupportedBlobFormat(
        found: "\(count) rounds of PBKDF2", reads: "1 to 12000000")
    ) {
      try NotesCrypto.unwrapKeyring(damaged, password: "password 12")
    }
  }
}

@Test func aChangedKeyringCarriesTheBuildsIterationCount() throws {
  let key = NotesCrypto.makeMasterKey()
  let sealed = try makeKeyringData(key: key, password: "old password 12")
  let sealedFields = try #require(
    try JSONSerialization.jsonObject(with: sealed) as? [String: Any],
    "the sealed keyring fixture is a JSON object")
  try #require(
    (sealedFields["iterations"] as? Int ?? 600_000) < 600_000,
    "the fixture was sealed at the build's own count, so a change that kept it would pass")
  let changed = try NotesCrypto.changePassword(
    ofKeyring: sealed, currentPassword: "old password 12", newPassword: "new password 12")
  let fields = try #require(
    try JSONSerialization.jsonObject(with: changed) as? [String: Any],
    "the changed keyring is a JSON object")

  #expect(fields["iterations"] as? Int == 600_000)
  #expect(fields["format"] as? Int == 1)
  #expect(fields["keyID"] as? String == NotesCrypto.keyID(for: key))
}

@Test func aKeyringNamingAnotherKDFIsRefusedAsAnotherFormat() throws {
  let key = NotesCrypto.makeMasterKey()
  var fields = try #require(
    JSONSerialization.jsonObject(with: try makeKeyringData(key: key, password: "test password 12"))
      as? [String: Any])
  #expect(fields["kdf"] as? String == "pbkdf2-sha256")

  fields["kdf"] = "scrypt"
  let otherKDF = try JSONSerialization.data(withJSONObject: fields)
  let refusal = NotesCrypto.Error.unsupportedBlobFormat(
    found: "the kdf \"scrypt\"", reads: "\"pbkdf2-sha256\"")
  #expect(throws: refusal) {
    try NotesCrypto.unwrapKeyring(otherKDF, password: "test password 12")
  }
  #expect(throws: refusal) {
    try NotesCrypto.keyringKeyID(otherKDF)
  }
}
