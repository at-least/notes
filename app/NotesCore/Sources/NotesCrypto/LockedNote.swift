import CryptoKit
import Foundation

/// A locked note's own content key: a fresh random key per lock, wrapped by
/// a KDF of the account password.
///
/// The master key cannot open a locked note,
/// so a device holding the Keychain key still cannot read it (user
/// 2026-11-25: the password is the only way in). The wrap's salt and
/// iterations stay in the blob's header, the one copy of them.
public struct LockedNoteKey: Sendable, Equatable {
    let symmetricKey: SymmetricKey
}

extension NotesCrypto {
    /// Blob layout, all fields fixed width after the format byte: the
    /// saltLength-byte salt, the iteration count as a big-endian UInt32, the
    /// wrap box (the 32-byte note key in a combined AES-GCM box, so 60 bytes),
    /// then the note box (combined, variable length).
    static let lockedFormatVersion: UInt8 = 0x02
    static let saltLength = 16
    static let lockedIterationsLength = 4
    static let lockedWrapLength = 60
    private static let lockedHeaderLength = 1 + saltLength + lockedIterationsLength + lockedWrapLength

    /// Encrypts a note under its own key and stores that key wrapped by the
    /// password.
    ///
    /// Returns the blob and the key, so the caller can keep the
    /// note open in memory without running the KDF again per edit.
    /// The KDF's work factor is not a choice the caller makes: the
    /// production path always seals at the OWASP figure, and only tests
    /// reach the `iterations:` overload through `@testable`.
    public static func makeLockedNote(
        _ text: String, id: String, password: String
    ) throws -> (blob: Data, key: LockedNoteKey) {
        try makeLockedNote(text, id: id, password: password, iterations: pbkdf2Iterations)
    }

    static func makeLockedNote(
        _ text: String, id: String, password: String, iterations: Int
    ) throws -> (blob: Data, key: LockedNoteKey) {
        let salt = try randomBytes(saltLength)
        let noteKey = SymmetricKey(size: .bits256)
        let lockedKey = LockedNoteKey(symmetricKey: noteKey)
        let wrapped = try sealWithPassword(
            noteKey.withUnsafeBytes(Data.init), password: password,
            salt: salt, iterations: iterations, aad: lockedWrapAAD(id)
        )
        let blob = lockedBlob(
            salt: salt, iterations: iterations, wrap: wrapped,
            noteBox: try sealedNoteBox(text, id: id, key: noteKey)
        )
        return (blob, lockedKey)
    }

    /// Decrypts a locked note with the account password.
    ///
    /// Throws authenticationFailed for a wrong password, a blob moved
    /// between notes, or any tampering — the caller treats them all the
    /// same way.
    public static func unlockLockedNote(
        _ blob: Data, id: String, password: String
    ) throws -> (text: String, key: LockedNoteKey) {
        let parsed = try parseLockedBlob(blob)
        let noteKey = SymmetricKey(
            data: try openWithPassword(
                parsed.wrap, password: password, salt: parsed.salt,
                iterations: parsed.iterations, aad: lockedWrapAAD(id)
            ))
        let key = LockedNoteKey(symmetricKey: noteKey)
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
        return lockedBlob(
            salt: parsed.salt, iterations: parsed.iterations, wrap: parsed.wrap,
            noteBox: try sealedNoteBox(text, id: id, key: key.symmetricKey)
        )
    }

    /// Opens the note box of a locked blob under a key the session holds.
    ///
    /// Internal so the tests can open a blob without running the KDF.
    static func openLockedNote(
        _ blob: Data, id: String, key: LockedNoteKey
    ) throws -> String {
        guard blob.first == lockedFormatVersion else {
            throw Error.unsupportedBlobFormat
        }
        let body = blob.dropFirst(lockedHeaderLength)
        return String(decoding: try openBox(body, key: key.symmetricKey, aad: lockedNoteAAD(id)), as: UTF8.self)
    }

    /// Re-wraps the locked note's key under the new password, for Change
    /// Password, which re-wraps every locked note.
    ///
    /// Throws authenticationFailed without producing anything when the
    /// current password is wrong.
    /// Like makeLockedNote's, the work factor is not the caller's choice;
    /// tests reach the `iterations:` overload through `@testable`.
    public static func rewrapLockedNote(
        _ blob: Data, id: String, currentPassword: String, newPassword: String
    ) throws -> Data {
        try rewrapLockedNote(
            blob, id: id, currentPassword: currentPassword, newPassword: newPassword,
            iterations: pbkdf2Iterations
        )
    }

    static func rewrapLockedNote(
        _ blob: Data, id: String, currentPassword: String, newPassword: String,
        iterations: Int
    ) throws -> Data {
        let (text, _) = try unlockLockedNote(blob, id: id, password: currentPassword)
        return try makeLockedNote(text, id: id, password: newPassword, iterations: iterations).blob
    }

    /// A blob starting with the locked format byte: the list shows a lock,
    /// search skips it, and only unlockLockedNote may read it.
    public static func isLockedNote(_ blob: Data) -> Bool {
        blob.first == lockedFormatVersion
    }

    private static func bigEndianUInt32(_ value: Int) -> Data {
        withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
    }

    private static func lockedBlob(salt: Data, iterations: Int, wrap: Data, noteBox: Data) -> Data {
        Data([lockedFormatVersion]) + salt + bigEndianUInt32(iterations) + wrap + noteBox
    }

    static func bigEndianUInt32Value(_ bytes: Data) -> Int {
        bytes.reduce(0) { ($0 << 8) | Int($1) }
    }

    private static func parseLockedBlob(_ blob: Data) throws -> (
        salt: Data, iterations: Int, wrap: Data
    ) {
        guard blob.first == lockedFormatVersion, blob.count >= lockedHeaderLength else {
            throw Error.unsupportedBlobFormat
        }
        let saltStart = 1
        let iterationsStart = saltStart + saltLength
        let wrapRange = iterationsStart + lockedIterationsLength..<lockedHeaderLength
        return (
            salt: blob.subdata(in: saltStart..<iterationsStart),
            iterations: bigEndianUInt32Value(blob.subdata(in: iterationsStart..<wrapRange.lowerBound)),
            wrap: blob.subdata(in: wrapRange)
        )
    }

    private static func sealedNoteBox(_ text: String, id: String, key: SymmetricKey) throws -> Data {
        try sealBox(Data(text.utf8), key: key, aad: lockedNoteAAD(id))
    }

    private static func lockedWrapAAD(_ id: String) -> Data {
        Data("notes/v1/lock/".utf8) + Data(id.utf8)
    }

    private static func lockedNoteAAD(_ id: String) -> Data {
        Data("notes/v1/lock-note/".utf8) + Data(id.utf8)
    }
}
