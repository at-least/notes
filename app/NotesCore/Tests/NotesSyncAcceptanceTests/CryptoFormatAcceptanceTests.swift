// Acceptance tests for the crypto formats: the note blob, the locked-note
// blob and the keyring blob are read by another build of this app (another
// device, a restored backup), so each is pinned by bytes sealed once by the
// build that wrote the format — a round trip through today's encoder and
// decoder would pass any change to both. The three goldens come from the
// public API alone (a fixed key, a fixed id, a fixed password): no testable
// import, no iteration count.
import CryptoKit
import Foundation
import NotesCrypto
import NotesSyncTestSupport
import Testing

/// The key every fixture below was sealed with: bytes 0x00...0x1f.
private let fixtureKey = SymmetricKey(data: Data((0..<32).map(UInt8.init)))

private let fixtureID = "0b79ec50-1111-4fbd-8654-4566a6b1a111"

private let fixturePassword = "fixture password 12"

private func fixtureBytes(_ base64: String) throws -> Data {
    try #require(Data(base64Encoded: base64), "the fixture literal is not base64")
}

@Test func aNoteBlobSealedByTheFormatWriterStillOpens() throws {
    // encryptNote("fixture note text\nsecond line", id: fixtureID, key: fixtureKey).
    let blob = try fixtureBytes(
        "AVWFkqD5V6+OrKjyhhOtFwrjAezVZk4Hye9EXuyisl1WmJ2vz3jOuJD7RrJkdvt6+o0QaBb4HyoYQg==")
    #expect(try NotesCrypto.decryptNote(blob, id: fixtureID, key: fixtureKey) == "fixture note text\nsecond line")
    // The box is bound to the note's id: the same bytes under another id
    // are tampering.
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.decryptNote(blob, id: testID(), key: fixtureKey)
    }
    // An ordinary note is not a locked one.
    #expect(!NotesCrypto.isLockedNote(blob))
}

@Test func aLockedBlobSealedByTheFormatWriterStillOpens() throws {
    // makeLockedNote("locked fixture text", id: fixtureID, password: fixturePassword).
    let blob = try fixtureBytes(
        "AqMW6iHldj5pgGqMexvGGiMACSfA7K8iMv6T81BheYXjTVg8sn/McsZIY5E84jsmEp4RriaXZuptR5hKt4iWFSxjomOXcjrqhnZZ02PfIvt1t78P37Nrm2ZnQNSvyqvYiamZ+XncXjGQo9WhwhlovlyvH9PuT6TBiwqlU7LBs6A="
    )
    #expect(NotesCrypto.isLockedNote(blob))
    let opened = try NotesCrypto.unlockLockedNote(blob, id: fixtureID, password: fixturePassword)
    #expect(opened.text == "locked fixture text")
    // The master key cannot open it, and neither can another id or password.
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.unlockLockedNote(blob, id: testID(), password: fixturePassword)
    }
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.unlockLockedNote(blob, id: fixtureID, password: "another password 12")
    }
    // The session's key reseals a new text into the same format.
    let resealed = try NotesCrypto.resealLockedNote("edited", id: fixtureID, blob: blob, key: opened.key)
    #expect(NotesCrypto.isLockedNote(resealed))
    #expect(try NotesCrypto.unlockLockedNote(resealed, id: fixtureID, password: fixturePassword).text == "edited")
}

@Test func aKeyringSealedByTheFormatWriterStillUnwraps() throws {
    // makeKeyring(masterKey: fixtureKey, password: fixturePassword).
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

/// The work factor travels inside the blob: a keyring sealed at another
/// count (the fixture's low one) unwraps through the public API.
@Test func unwrapReadsTheWorkFactorFromTheBlob() throws {
    let key = NotesCrypto.generateMasterKey()
    let sealed = try makeKeyringData(key: key, password: "old password 12")
    let keyID = try NotesCrypto.keyringKeyID(sealed)
    #expect(NotesCrypto.keyID(for: key) == keyID)
    #expect(
        try NotesCrypto.unwrapKeyring(sealed, password: "old password 12").withUnsafeBytes(Data.init)
            == key.withUnsafeBytes(Data.init))
}

/// A change of password keeps the master key and the key id and drops the
/// old password.
@Test func changePasswordKeepsTheKeyAndDropsTheOldPassword() throws {
    let key = NotesCrypto.generateMasterKey()
    let sealed = try makeKeyringData(key: key, password: "old password 12")
    let keyID = try NotesCrypto.keyringKeyID(sealed)
    let changed = try NotesCrypto.changePassword(sealed, currentPassword: "old password 12", newPassword: "new password 12")
    #expect(try NotesCrypto.keyringKeyID(changed) == keyID)
    #expect(
        try NotesCrypto.unwrapKeyring(changed, password: "new password 12").withUnsafeBytes(Data.init)
            == key.withUnsafeBytes(Data.init))
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.unwrapKeyring(changed, password: "old password 12")
    }
    // A wrong current password produces nothing.
    #expect(throws: NotesCrypto.Error.self) {
        try NotesCrypto.changePassword(sealed, currentPassword: "wrong password 12", newPassword: "new password 12")
    }
}

/// A blob another build wrote in another keyring format is refused.
///
/// It is refused the way a wrong leading byte refuses a note blob, before
/// the KDF runs, so a key read out of it by luck of the layout is never
/// returned. One with no `format` at all the decoder refuses first.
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

    // The decoder refuses a missing field (keyNotFound) before the guard.
    keyringFields["format"] = nil
    let formatMissing = try JSONSerialization.data(withJSONObject: keyringFields)
    #expect(throws: DecodingError.self) {
        try NotesCrypto.unwrapKeyring(formatMissing, password: fixturePassword)
    }
    #expect(throws: DecodingError.self) {
        try NotesCrypto.keyringKeyID(formatMissing)
    }
}
