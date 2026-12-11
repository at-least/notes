import CryptoKit
import Foundation

/// The stored keyring's JSON: every key is spelled in CodingKeys, so a renamed property leaves the stored names alone.
struct KeyringBlob: Codable {
    struct Wrap: Codable {
        let salt: Data
        let sealed: Data

        enum CodingKeys: String, CodingKey {
            case salt = "salt"
            case sealed = "sealed"
        }
    }
    struct Wraps: Codable {
        let password: Wrap

        enum CodingKeys: String, CodingKey {
            case password = "password"
        }
    }
    let format: Int
    let keyID: String
    let kdf: String
    let iterations: Int
    let wraps: Wraps

    enum CodingKeys: String, CodingKey {
        case format = "format"
        case keyID = "keyID"
        case kdf = "kdf"
        case iterations = "iterations"
        case wraps = "wraps"
    }
}

extension NotesCrypto {
    fileprivate static let keyringFormatVersion = 1

    public static func makeKeyring(masterKey: SymmetricKey, password: String) throws -> Data {
        try makeKeyring(masterKey: masterKey, password: password, iterations: pbkdf2Iterations)
    }

    static func makeKeyring(
        masterKey: SymmetricKey, password: String, iterations: Int
    ) throws -> Data {
        try KeyringBlob(
            format: keyringFormatVersion,
            keyID: keyID(for: masterKey),
            kdf: KeyringBlob.kdfName,
            iterations: iterations,
            wraps: KeyringBlob.Wraps(
                password: try wrap(masterKey: masterKey, password: password, iterations: iterations)
            )
        ).encoded()
    }

    public static func unwrapKeyring(_ keyringBlob: Data, password: String) throws -> SymmetricKey {
        let keyring = try KeyringBlob(decoded: keyringBlob)
        return try unwrap(keyring.wraps.password, password: password, iterations: keyring.iterations)
    }

    public static func changePassword(
        ofKeyring keyringBlob: Data, currentPassword: String, newPassword: String
    ) throws -> Data {
        let keyring = try KeyringBlob(decoded: keyringBlob)
        let masterKey = try unwrap(
            keyring.wraps.password, password: currentPassword, iterations: keyring.iterations
        )
        let updated = KeyringBlob(
            format: NotesCrypto.keyringFormatVersion,
            keyID: keyring.keyID,
            kdf: KeyringBlob.kdfName,
            iterations: pbkdf2Iterations,
            wraps: KeyringBlob.Wraps(
                password: try wrap(masterKey: masterKey, password: newPassword, iterations: pbkdf2Iterations)
            )
        )
        return try updated.encoded()
    }

    public static func keyringKeyID(_ keyringBlob: Data) throws -> String {
        try KeyringBlob(decoded: keyringBlob).keyID
    }

    private static func wrap(masterKey: SymmetricKey, password: String, iterations: Int) throws -> KeyringBlob.Wrap {
        let salt = freshSalt()
        return KeyringBlob.Wrap(
            salt: salt,
            sealed: try seal(
                masterKey.withUnsafeBytes(Data.init), password: password,
                salt: salt, iterations: iterations, aad: wrapAAD
            )
        )
    }

    private static func unwrap(_ wrap: KeyringBlob.Wrap, password: String, iterations: Int) throws -> SymmetricKey {
        SymmetricKey(
            data: try open(
                wrap.sealed, password: password, salt: wrap.salt,
                iterations: iterations, aad: wrapAAD
            ))
    }

    private static let wrapAAD = Data("notes/v1/keyring/password".utf8)
}

extension KeyringBlob {
    static let kdfName = "pbkdf2-sha256"

    fileprivate func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    fileprivate init(decoded blob: Data) throws {
        let keyring: KeyringBlob
        do {
            keyring = try JSONDecoder().decode(KeyringBlob.self, from: blob)
        } catch {
            throw NotesCrypto.Error.unsupportedBlobFormat
        }
        guard keyring.format == NotesCrypto.keyringFormatVersion, keyring.kdf == Self.kdfName else {
            throw NotesCrypto.Error.unsupportedBlobFormat
        }
        self = keyring
    }
}
