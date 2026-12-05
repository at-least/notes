import CryptoKit
import Foundation

public struct LockedNoteKey: Sendable, Equatable {
    let symmetricKey: SymmetricKey
    let header: Data
}

extension NotesCrypto {
    static let lockedFormatVersion: UInt8 = 0x02
    static let saltLength = 16
    static let lockedIterationsLength = 4
    private static let gcmNonceLength = 12
    private static let noteKeyLength = 32
    private static let gcmTagLength = 16
    static let lockedWrapLength = gcmNonceLength + noteKeyLength + gcmTagLength
    private static let lockedHeaderLength = 1 + saltLength + lockedIterationsLength + lockedWrapLength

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

    public static func sealLockedNote(_ text: String, id: String, key: LockedNoteKey) throws -> Data {
        key.header + (try sealBox(Data(text.utf8), key: key.symmetricKey, aad: lockedNoteAAD(id)))
    }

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

    static func openLockedNote(
        _ blob: Data, id: String, key: LockedNoteKey
    ) throws -> String {
        guard blob.first == lockedFormatVersion else {
            throw Error.unsupportedBlobFormat
        }
        let body = blob.dropFirst(lockedHeaderLength)
        return String(decoding: try openBox(body, key: key.symmetricKey, aad: lockedNoteAAD(id)), as: UTF8.self)
    }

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
