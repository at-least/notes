import CryptoKit
import Foundation

/// A locked note's own content key: a fresh random key per lock, wrapped by
/// a KDF of the account password. The master key cannot open a locked note,
/// so a device holding the Keychain key still cannot read it. The password
/// is the only way in, the same as the keyring (user 2026-11-25).
public struct LockedNoteKey: Sendable, Equatable {
    let key: SymmetricKey
    let salt: Data
    let iterations: Int

    init(key: SymmetricKey, salt: Data, iterations: Int) {
        self.key = key
        self.salt = salt
        self.iterations = iterations
    }
}

extension NotesCrypto {
    /// Blob layout, all fields fixed width after the format byte: the 16-byte
    /// salt, the iteration count as a big-endian UInt32, the wrap box (the
    /// 32-byte note key in a combined AES-GCM box, so 60 bytes), then the
    /// note box (combined, variable length).
    static let lockedFormatVersion: UInt8 = 0x02
    static let lockedSaltLength = 16
    static let lockedIterationsLength = 4
    static let lockedWrapLength = 60
    static let lockedWrapAADPrefix = "notes/v1/lock/"
    static let lockedNoteAADPrefix = "notes/v1/lock-note/"

    /// Encrypts a note under its own key and stores that key wrapped by the
    /// password. Returns the blob and the key, so the caller can keep the
    /// note open in memory without running the KDF again per edit.
    public static func makeLockedNote(
        _ text: String, id: String, password: String, iterations: Int = 600_000
    ) throws -> (blob: Data, key: LockedNoteKey) {
        var salt = Data(count: lockedSaltLength)
        let status = salt.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, lockedSaltLength, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw Error.kdfFailed(Int32(status))
        }
        let noteKey = SymmetricKey(size: .bits256)
        let lockedKey = LockedNoteKey(key: noteKey, salt: salt, iterations: iterations)
        let wrapped = try wrapKey(noteKey, id: id, password: password, salt: salt, iterations: iterations)
        let blob = Data([lockedFormatVersion]) + salt + u32BE(iterations) + wrapped
            + (try sealedNoteBox(text, id: id, key: noteKey))
        return (blob, lockedKey)
    }

    /// Decrypts a locked note with the account password. Throws
    /// authenticationFailed for a wrong password, a blob moved between notes,
    /// or any tampering — the caller treats them all the same way.
    public static func unlockLockedNote(
        _ blob: Data, id: String, password: String
    ) throws -> (text: String, key: LockedNoteKey) {
        let parsed = try parseLockedBlob(blob)
        let wrapRange = 1 + lockedSaltLength + lockedIterationsLength ..< 1 + lockedSaltLength + lockedIterationsLength + lockedWrapLength
        let noteKey = try openKey(
            blob.subdata(in: wrapRange), id: id, password: password,
            salt: parsed.salt, iterations: parsed.iterations
        )
        let key = LockedNoteKey(key: noteKey, salt: parsed.salt, iterations: parsed.iterations)
        let text = try openLockedNote(blob, id: id, key: key)
        return (text, key)
    }

    /// Re-encrypts edited text under the open note's own key, keeping the
    /// original blob's wrap header: fast, no KDF, so the editor can call it
    /// on every change.
    public static func resealLockedNote(
        _ text: String, id: String, blob: Data, key: LockedNoteKey
    ) throws -> Data {
        let parsed = try parseLockedBlob(blob)
        let wrapRange = 1 + lockedSaltLength + lockedIterationsLength
            ..< 1 + lockedSaltLength + lockedIterationsLength + lockedWrapLength
        return Data([lockedFormatVersion]) + parsed.salt + u32BE(parsed.iterations)
            + blob.subdata(in: wrapRange) + (try sealedNoteBox(text, id: id, key: key.key))
    }

    public static func openLockedNote(
        _ blob: Data, id: String, key: LockedNoteKey
    ) throws -> String {
        guard blob.first == lockedFormatVersion else {
            throw Error.unsupportedBlobFormat
        }
        let body = blob.dropFirst(1 + lockedSaltLength + lockedIterationsLength + lockedWrapLength)
        let aad = Data(lockedNoteAADPrefix.utf8) + Data(id.utf8)
        do {
            let sealed = try AES.GCM.SealedBox(combined: body)
            let plain = try AES.GCM.open(sealed, using: key.key, authenticating: aad)
            return String(decoding: plain, as: UTF8.self)
        } catch {
            throw Error.authenticationFailed
        }
    }

    /// Change Password re-wraps every locked note: opens with the current
    /// password, then seals under a fresh salt with the new one. Throws
    /// authenticationFailed without producing anything when the current
    /// password is wrong.
    public static func rewrapLockedNote(
        _ blob: Data, id: String, currentPassword: String, newPassword: String,
        iterations: Int = 600_000
    ) throws -> Data {
        let (text, _) = try unlockLockedNote(blob, id: id, password: currentPassword)
        var salt = Data(count: lockedSaltLength)
        let status = salt.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, lockedSaltLength, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw Error.kdfFailed(Int32(status))
        }
        let noteKey = SymmetricKey(size: .bits256)
        let wrapped = try wrapKey(noteKey, id: id, password: newPassword, salt: salt, iterations: iterations)
        return Data([lockedFormatVersion]) + salt + u32BE(iterations) + wrapped
            + (try sealedNoteBox(text, id: id, key: noteKey))
    }

    /// A blob starting with the locked format byte: the list shows a lock,
    /// search skips it, and only unlockLockedNote may read it.
    public static func blobIsLockedNote(_ blob: Data) -> Bool {
        blob.first == lockedFormatVersion
    }

    static func u32BE(_ value: Int) -> Data {
        withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
    }

    static func u32BEValue(_ data: Data) -> Int {
        data.reduce(0) { ($0 << 8) | Int($1) }
    }

    static func parseLockedBlob(_ blob: Data) throws -> (salt: Data, iterations: Int) {
        guard blob.first == lockedFormatVersion,
              blob.count >= 1 + lockedSaltLength + lockedIterationsLength + lockedWrapLength
        else {
            throw Error.unsupportedBlobFormat
        }
        let saltStart = 1
        let iterationsStart = saltStart + lockedSaltLength
        return (
            salt: blob.subdata(in: saltStart ..< iterationsStart),
            iterations: u32BEValue(blob.subdata(in: iterationsStart ..< iterationsStart + lockedIterationsLength))
        )
    }

    /// The note box alone: combined AES-GCM of the text under the note's own
    /// key, bound to the id.
    static func sealedNoteBox(_ text: String, id: String, key: SymmetricKey) throws -> Data {
        let aad = Data(lockedNoteAADPrefix.utf8) + Data(id.utf8)
        let sealed = try AES.GCM.seal(Data(text.utf8), using: key, authenticating: aad)
        guard let combined = sealed.combined else {
            throw Error.authenticationFailed
        }
        return combined
    }

    static func wrapKey(
        _ key: SymmetricKey, id: String, password: String, salt: Data, iterations: Int
    ) throws -> Data {
        let aad = Data(lockedWrapAADPrefix.utf8) + Data(id.utf8)
        let wrappingKey = try deriveKey(password: Data(password.utf8), salt: salt, iterations: iterations)
        let sealed = try AES.GCM.seal(key.withUnsafeBytes(Data.init), using: wrappingKey, authenticating: aad)
        guard let combined = sealed.combined else {
            throw Error.authenticationFailed
        }
        return combined
    }

    static func openKey(
        _ wrapped: Data, id: String, password: String, salt: Data, iterations: Int
    ) throws -> SymmetricKey {
        let aad = Data(lockedWrapAADPrefix.utf8) + Data(id.utf8)
        let wrappingKey = try deriveKey(password: Data(password.utf8), salt: salt, iterations: iterations)
        do {
            let sealed = try AES.GCM.SealedBox(combined: wrapped)
            let plain = try AES.GCM.open(sealed, using: wrappingKey, authenticating: aad)
            return SymmetricKey(data: plain)
        } catch {
            throw Error.authenticationFailed
        }
    }
}
