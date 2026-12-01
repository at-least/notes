import CryptoKit
import Foundation

struct KeyringBlob: Codable {
    struct Wrap: Codable {
        let salt: Data
        let sealed: Data
    }
    struct Wraps: Codable {
        let password: Wrap
    }
    let format: Int
    let keyID: String
    let kdf: String
    let iterations: Int
    let wraps: Wraps
}

extension NotesCrypto {
    /// The keyring format this build writes and the only one it reads.
    static let keyringFormatVersion = 1

    /// Seals the master key under the password and returns the keyring
    /// blob.
    ///
    /// The password is the only way in: forgotten means the notes stay
    /// encrypted (user 2026-11-25, no recovery code).
    ///
    /// The KDF's work factor is not a choice the caller makes: the
    /// production path always seals at the OWASP figure, and only tests
    /// reach the `iterations:` overload through `@testable`.
    public static func makeKeyring(masterKey: SymmetricKey, password: String) throws -> Data {
        try makeKeyring(masterKey: masterKey, password: password, iterations: pbkdf2Iterations)
    }

    static func makeKeyring(
        masterKey: SymmetricKey, password: String, iterations: Int
    ) throws -> Data {
        try KeyringBlob(
            format: keyringFormatVersion,
            keyID: keyID(for: masterKey),
            kdf: "pbkdf2-sha256",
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

    /// Re-wraps the master key under the new password and returns the new
    /// keyring blob; other devices keep working, they hold the same master
    /// key.
    ///
    /// The rewrap applies the current work factor (600,000 PBKDF2
    /// iterations), so a keyring made with fewer comes back upgraded.
    public static func changePassword(
        _ keyringBlob: Data, currentPassword: String, newPassword: String
    ) throws -> Data {
        let keyring = try KeyringBlob(decoded: keyringBlob)
        let masterKey = try unwrap(
            keyring.wraps.password, password: currentPassword, iterations: keyring.iterations
        )
        let updated = KeyringBlob(
            format: keyring.format,
            keyID: keyring.keyID,
            kdf: keyring.kdf,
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
        let salt = try randomBytes(saltLength)
        return KeyringBlob.Wrap(
            salt: salt,
            sealed: try sealWithPassword(
                masterKey.withUnsafeBytes(Data.init), password: password,
                salt: salt, iterations: iterations, aad: wrapAAD
            )
        )
    }

    private static func unwrap(_ wrap: KeyringBlob.Wrap, password: String, iterations: Int) throws -> SymmetricKey {
        SymmetricKey(
            data: try openWithPassword(
                wrap.sealed, password: password, salt: wrap.salt,
                iterations: iterations, aad: wrapAAD
            ))
    }

    private static let wrapAAD = Data("notes/v1/keyring/password".utf8)
}

extension KeyringBlob {
    fileprivate func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// The one decoder behind `unwrapKeyring`, `keyringKeyID` and
    /// `changePassword`. `format` is checked before any field is used, as
    /// the note blobs check their leading byte: a blob written by a later
    /// format may lay the wraps out differently, and a key read out of it
    /// by luck of the layout would be the wrong one. `iterations` is not
    /// versioned: the reader takes it from the blob (PLAN.md, Crypto).
    fileprivate init(decoded blob: Data) throws {
        let keyring = try JSONDecoder().decode(KeyringBlob.self, from: blob)
        guard keyring.format == NotesCrypto.keyringFormatVersion else {
            throw NotesCrypto.Error.unsupportedBlobFormat
        }
        self = keyring
    }
}
