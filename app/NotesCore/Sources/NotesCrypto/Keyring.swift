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
    /// The password is the only way in: forgotten means the notes stay
    /// encrypted (user 2026-11-25, no recovery code).
    public static func makeKeyring(
        masterKey: SymmetricKey, password: String,
        iterations: Int = 600_000
    ) throws -> Data {
        try KeyringBlob(
            format: 1,
            keyID: keyID(for: masterKey),
            kdf: "pbkdf2-sha256",
            iterations: iterations,
            wraps: KeyringBlob.Wraps(
                password: try wrap(masterKey: masterKey, password: password, iterations: iterations)
            )
        ).encoded()
    }

    public static func unwrapKeyring(_ keyringData: Data, password: String) throws -> SymmetricKey {
        let keyring = try KeyringBlob(decoded: keyringData)
        return try unseal(keyring.wraps.password, password: password, iterations: keyring.iterations)
    }

    /// Other devices keep working: they hold the same master key. The new
    /// wrap always uses pbkdf2Iterations, so a keyring made with fewer
    /// upgrades to the current count.
    public static func changePassword(
        _ keyringData: Data, currentPassword: String, newPassword: String
    ) throws -> Data {
        let keyring = try KeyringBlob(decoded: keyringData)
        let masterKey = try unseal(
            keyring.wraps.password, password: currentPassword, iterations: keyring.iterations
        )
        let updated = try KeyringBlob(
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

    public static func keyringKeyID(_ keyringData: Data) throws -> String {
        try KeyringBlob(decoded: keyringData).keyID
    }

    private static func wrap(masterKey: SymmetricKey, password: String, iterations: Int) throws -> KeyringBlob.Wrap {
        let salt = try randomBytes(saltLength)
        let wrappingKey = try deriveKey(password: Data(password.utf8), salt: salt, iterations: iterations)
        return KeyringBlob.Wrap(
            salt: salt,
            sealed: try sealBox(masterKey.withUnsafeBytes(Data.init), key: wrappingKey, aad: wrapAAD)
        )
    }

    private static func unseal(_ chosen: KeyringBlob.Wrap, password: String, iterations: Int) throws -> SymmetricKey {
        let wrappingKey = try deriveKey(password: Data(password.utf8), salt: chosen.salt, iterations: iterations)
        return SymmetricKey(data: try openBox(chosen.sealed, key: wrappingKey, aad: wrapAAD))
    }

    private static let wrapAAD = Data("notes/v1/keyring/password".utf8)
}

extension KeyringBlob {
    fileprivate func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    fileprivate init(decoded data: Data) throws {
        self = try JSONDecoder().decode(KeyringBlob.self, from: data)
    }
}
