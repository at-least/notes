// The goldens are bytes sealed once by the build that wrote each format: a round trip through today's encoder
// and decoder would pass a change made to both.
import CryptoKit
import Foundation
import NotesCrypto
import NotesSyncTestSupport
import Testing

private let fixtureKey = SymmetricKey(data: Data((0..<32).map(UInt8.init)))

private let fixtureID = "0b79ec50-1111-4fbd-8654-4566a6b1a111"

private let fixturePassword = "fixture password 12"

private func fixtureBytes(_ base64: String) throws -> Data {
    try #require(Data(base64Encoded: base64), "the fixture literal is not base64")
}

@Test func aNoteBlobSealedByTheFormatWriterStillOpens() throws {
    let blob = try fixtureBytes(
        "AVWFkqD5V6+OrKjyhhOtFwrjAezVZk4Hye9EXuyisl1WmJ2vz3jOuJD7RrJkdvt6+o0QaBb4HyoYQg==")
    #expect(try NotesCrypto.decryptNote(blob, id: fixtureID, key: fixtureKey) == "fixture note text\nsecond line")
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.decryptNote(blob, id: testID(), key: fixtureKey)
    }
    #expect(!NotesCrypto.isLockedNote(blob))
}

@Test func aLockedBlobSealedByTheFormatWriterStillOpens() throws {
    let blob = try fixtureBytes(
        "AqMW6iHldj5pgGqMexvGGiMACSfA7K8iMv6T81BheYXjTVg8sn/McsZIY5E84jsmEp4RriaXZuptR5hKt4iWFSxjomOXcjrqhnZZ02PfIvt1t78P37Nrm2ZnQNSvyqvYiamZ+XncXjGQo9WhwhlovlyvH9PuT6TBiwqlU7LBs6A="
    )
    #expect(NotesCrypto.isLockedNote(blob))
    let opened = try NotesCrypto.unlockLockedNote(blob, id: fixtureID, password: fixturePassword)
    #expect(opened.text == "locked fixture text")
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.unlockLockedNote(blob, id: testID(), password: fixturePassword)
    }
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.unlockLockedNote(blob, id: fixtureID, password: "another password 12")
    }
    let editedBlob = try NotesCrypto.sealLockedNote("edited", key: opened.key)
    #expect(NotesCrypto.isLockedNote(editedBlob))
    #expect(try NotesCrypto.unlockLockedNote(editedBlob, id: fixtureID, password: fixturePassword).text == "edited")
}

@Test func aKeyringSealedByTheFormatWriterStillUnwraps() throws {
    let keyring = try fixtureBytes(
        "eyJmb3JtYXQiOjEsIml0ZXJhdGlvbnMiOjYwMDAwMCwia2RmIjoicGJrZGYyLXNoYTI1NiIsImtleUlEIjoiOThiMzc2NTdkMzI0OGUzZCIsIndyYXBzIjp7InBhc3N3b3JkIjp7InNhbHQiOiJCZzJHd3g1UTZBamhrWmNUZGVLeW9BPT0iLCJzZWFsZWQiOiIxemJRMjJlaFhEakJOdnkyOU1KV2JMdlB5Z1crUEdqN3VYcjRuRFlSQmtublgrenpTYnJrTU5lWmdtYmNYMmpDOFZCRUtoZmpEcm94XC9XTFoifX19"
    )
    #expect(NotesCrypto.keyID(for: fixtureKey) == "98b37657d3248e3d")
    #expect(try NotesCrypto.keyringKeyID(keyring) == "98b37657d3248e3d")
    let unwrapped = try NotesCrypto.unwrapKeyring(keyring, password: fixturePassword)
    #expect(unwrapped.withUnsafeBytes(Data.init) == fixtureKey.withUnsafeBytes(Data.init))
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
        try NotesCrypto.unwrapKeyring(sealed, password: "old password 12").withUnsafeBytes(Data.init)
            == key.withUnsafeBytes(Data.init))
}

@Test func changePasswordKeepsTheKeyAndDropsTheOldPassword() throws {
    let key = NotesCrypto.makeMasterKey()
    let sealed = try makeKeyringData(key: key, password: "old password 12")
    let keyID = try NotesCrypto.keyringKeyID(sealed)
    let changed = try NotesCrypto.changePassword(
        ofKeyring: sealed, currentPassword: "old password 12", newPassword: "new password 12")
    #expect(try NotesCrypto.keyringKeyID(changed) == keyID)
    #expect(
        try NotesCrypto.unwrapKeyring(changed, password: "new password 12").withUnsafeBytes(Data.init)
            == key.withUnsafeBytes(Data.init))
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.unwrapKeyring(changed, password: "old password 12")
    }
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.changePassword(ofKeyring: sealed, currentPassword: "wrong password 12", newPassword: "new password 12")
    }
}

@Test func aKeyringOfAnotherFormatIsRefused() throws {
    let keyring = try fixtureBytes(
        "eyJmb3JtYXQiOjEsIml0ZXJhdGlvbnMiOjYwMDAwMCwia2RmIjoicGJrZGYyLXNoYTI1NiIsImtleUlEIjoiOThiMzc2NTdkMzI0OGUzZCIsIndyYXBzIjp7InBhc3N3b3JkIjp7InNhbHQiOiJCZzJHd3g1UTZBamhrWmNUZGVLeW9BPT0iLCJzZWFsZWQiOiIxemJRMjJlaFhEakJOdnkyOU1KV2JMdlB5Z1crUEdqN3VYcjRuRFlSQmtublgrenpTYnJrTU5lWmdtYmNYMmpDOFZCRUtoZmpEcm94XC9XTFoifX19"
    )
    var keyringFields = try #require(
        JSONSerialization.jsonObject(with: keyring) as? [String: Any],
        "the keyring golden is a JSON object")
    #expect(keyringFields["format"] as? Int == 1)

    keyringFields["format"] = 2
    let formatTwo = try JSONSerialization.data(withJSONObject: keyringFields)
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.unwrapKeyring(formatTwo, password: fixturePassword)
    }
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.keyringKeyID(formatTwo)
    }

    keyringFields["format"] = nil
    let formatMissing = try JSONSerialization.data(withJSONObject: keyringFields)
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.unwrapKeyring(formatMissing, password: fixturePassword)
    }
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.keyringKeyID(formatMissing)
    }
}

@Test func aNoteBlobThatStartsWithAnotherFormatsByteIsRefusedAsThat() throws {
    let key = NotesCrypto.makeMasterKey()
    let (locked, _) = try makeLockedNoteData("locked elsewhere", id: fixtureID, password: fixturePassword)
    let sealed = try NotesCrypto.encryptNote("plain", id: fixtureID, key: key)

    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.decryptNote(locked, id: fixtureID, key: key)
    }
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.decryptNote(Data([0x00]) + sealed.dropFirst(), id: fixtureID, key: key)
    }
    #expect(try NotesCrypto.decryptNote(sealed, id: fixtureID, key: key) == "plain")
}

@Test func aLockedBlobShorterThanItsHeaderIsRefusedAsAnotherFormat() throws {
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.unlockLockedNote(Data(), id: fixtureID, password: fixturePassword)
    }
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.unlockLockedNote(Data([0x02, 0x01, 0x02, 0x03]), id: fixtureID, password: fixturePassword)
    }
}

@Test func aKeyringWhoseIterationCountPBKDF2CannotTakeIsRefusedAsAnotherFormat() throws {
    let key = NotesCrypto.makeMasterKey()
    let sealed = try makeKeyringData(key: key, password: "password 12")
    var fields = try #require(
        try JSONSerialization.jsonObject(with: sealed) as? [String: Any], "the keyring is a JSON object")

    for count in [0, -1, 4_294_967_297] {
        fields["iterations"] = count
        let damaged = try JSONSerialization.data(withJSONObject: fields)
        #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
            try NotesCrypto.unwrapKeyring(damaged, password: "password 12")
        }
    }
}

@Test func aChangedKeyringCarriesTheBuildsIterationCount() throws {
    let key = NotesCrypto.makeMasterKey()
    let sealed = try makeKeyringData(key: key, password: "old password 12")
    let sealedFields = try #require(
        try JSONSerialization.jsonObject(with: sealed) as? [String: Any], "the sealed keyring fixture is a JSON object")
    try #require(
        (sealedFields["iterations"] as? Int ?? 600_000) < 600_000,
        "the fixture was sealed at the build's own count, so a change that kept it would pass")
    let changed = try NotesCrypto.changePassword(
        ofKeyring: sealed, currentPassword: "old password 12", newPassword: "new password 12")
    let fields = try #require(
        try JSONSerialization.jsonObject(with: changed) as? [String: Any], "the changed keyring is a JSON object")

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
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.unwrapKeyring(otherKDF, password: "test password 12")
    }
    #expect(throws: NotesCrypto.Error.unsupportedBlobFormat) {
        try NotesCrypto.keyringKeyID(otherKDF)
    }
}
