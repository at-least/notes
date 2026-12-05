import CryptoKit
import Foundation

/// A locked note's own content key: a fresh random key per lock, wrapped by
/// a KDF of the account password.
///
/// The master key cannot open a locked note,
/// so a device holding the Keychain key still cannot read it (the password
/// is the only way in). The key carries the wrap it was made or unwrapped
/// with, so every blob sealed under it opens under that password.
public struct LockedNoteKey: Sendable, Equatable {
    let symmetricKey: SymmetricKey
    /// The blob's bytes before the note box: the format byte, the salt, the
    /// iteration count and the wrapped key.
    let header: Data
}

extension NotesCrypto {
    /// The leading byte of a locked note's blob.
    ///
    /// The layout after it, all fields fixed width: the saltLength-byte
    /// salt, the iteration count as a big-endian UInt32, the wrap box (the
    /// 32-byte note key in a combined AES-GCM box, so 60 bytes), then the
    /// note box (combined, variable length).
    static let lockedFormatVersion: UInt8 = 0x02
    static let saltLength = 16
    static let lockedIterationsLength = 4
    static let lockedWrapLength = 60
    private static let lockedHeaderLength = 1 + saltLength + lockedIterationsLength + lockedWrapLength

    /// Draws a note's key and wraps it by the password: a lock's one KDF,
    /// run before the text is known.
    ///
    /// The KDF's work factor is not a choice the caller makes: the
    /// production path always wraps at the OWASP figure, and only tests
    /// reach the `iterations:` overload through `@testable`.
    public static func makeLockedNoteKey(id: String, password: String) throws -> LockedNoteKey {
        try makeLockedNoteKey(id: id, password: password, iterations: pbkdf2Iterations)
    }

    static func makeLockedNoteKey(id: String, password: String, iterations: Int) throws -> LockedNoteKey {
        let salt = try randomBytes(saltLength)
        let noteKey = SymmetricKey(size: .bits256)
        let wrapped = try sealWithPassword(
            noteKey.withUnsafeBytes(Data.init), password: password,
            salt: salt, iterations: iterations, aad: lockedWrapAAD(id)
        )
        return LockedNoteKey(
            symmetricKey: noteKey,
            header: Data([lockedFormatVersion]) + salt + bigEndianUInt32(iterations) + wrapped
        )
    }

    /// Encrypts a text under the note's key into its blob: no KDF, so the
    /// editor can call it on every change.
    public static func sealLockedNote(_ text: String, id: String, key: LockedNoteKey) throws -> Data {
        key.header + (try sealBox(Data(text.utf8), key: key.symmetricKey, aad: lockedNoteAAD(id)))
    }

    /// A key for a new lock and the text sealed under it.
    public static func makeLockedNote(
        _ text: String, id: String, password: String
    ) throws -> (blob: Data, key: LockedNoteKey) {
        try makeLockedNote(text, id: id, password: password, iterations: pbkdf2Iterations)
    }

    static func makeLockedNote(
        _ text: String, id: String, password: String, iterations: Int
    ) throws -> (blob: Data, key: LockedNoteKey) {
        let key = try makeLockedNoteKey(id: id, password: password, iterations: iterations)
        return (try sealLockedNote(text, id: id, key: key), key)
    }

    /// Decrypts a locked note with the account password.
    ///
    /// Throws authenticationFailed for a wrong password, a blob moved
    /// between notes, or any tampering — the app's prompt gives these one
    /// sentence — and unsupportedBlobFormat for a blob this reader does
    /// not know, which the prompt answers on its own.
    ///
    /// A change of password is this open under the current password, then
    /// makeLockedNote under the new one: a re-wrap is a seal, and the seal
    /// hands back the key it drew, so an open copy adopts it without a
    /// third KDF.
    public static func unlockLockedNote(
        _ blob: Data, id: String, password: String
    ) throws -> (text: String, key: LockedNoteKey) {
        let parsed = try parseLockedBlob(blob)
        let noteKey = SymmetricKey(
            data: try openWithPassword(
                parsed.wrap, password: password, salt: parsed.salt,
                iterations: parsed.iterations, aad: lockedWrapAAD(id)
            ))
        let key = LockedNoteKey(symmetricKey: noteKey, header: Data(blob.prefix(lockedHeaderLength)))
        let text = try openLockedNote(blob, id: id, key: key)
        return (text, key)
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

    /// A blob starting with the locked format byte: the list shows a lock,
    /// search skips it, and only unlockLockedNote may read it.
    public static func isLockedNote(_ blob: Data) -> Bool {
        blob.first == lockedFormatVersion
    }

    private static func bigEndianUInt32(_ value: Int) -> Data {
        withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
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

    private static func lockedWrapAAD(_ id: String) -> Data {
        Data("notes/v1/lock/".utf8) + Data(id.utf8)
    }

    private static func lockedNoteAAD(_ id: String) -> Data {
        Data("notes/v1/lock-note/".utf8) + Data(id.utf8)
    }
}
