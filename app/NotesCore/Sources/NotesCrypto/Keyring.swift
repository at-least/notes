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

    /// Other devices keep working: they hold the same master key.
    public static func changePassword(
        _ keyringData: Data, currentPassword: String, newPassword: String,
        iterations: Int = 600_000
    ) throws -> Data {
        let keyring = try KeyringBlob(decoded: keyringData)
        let masterKey = try unseal(
            keyring.wraps.password, password: currentPassword, iterations: keyring.iterations
        )
        let updated = try KeyringBlob(
            format: keyring.format,
            keyID: keyring.keyID,
            kdf: keyring.kdf,
            iterations: iterations,
            wraps: KeyringBlob.Wraps(
                password: try wrap(masterKey: masterKey, password: newPassword, iterations: iterations)
            )
        )
        return try updated.encoded()
    }

    public static func keyringKeyID(_ keyringData: Data) throws -> String {
        try KeyringBlob(decoded: keyringData).keyID
    }

    static func wrap(masterKey: SymmetricKey, password: String, iterations: Int) throws -> KeyringBlob.Wrap {
        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, 16, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw Error.kdfFailed(Int32(status))
        }
        let wrappingKey = try deriveKey(password: Data(password.utf8), salt: salt, iterations: iterations)
        let sealed = try AES.GCM.seal(
            masterKey.withUnsafeBytes(Data.init), using: wrappingKey, authenticating: wrapAAD
        )
        guard let combined = sealed.combined else {
            throw Error.authenticationFailed
        }
        return KeyringBlob.Wrap(salt: salt, sealed: combined)
    }

    static func unseal(_ chosen: KeyringBlob.Wrap, password: String, iterations: Int) throws -> SymmetricKey {
        let wrappingKey = try deriveKey(password: Data(password.utf8), salt: chosen.salt, iterations: iterations)
        do {
            let sealed = try AES.GCM.SealedBox(combined: chosen.sealed)
            let plain = try AES.GCM.open(sealed, using: wrappingKey, authenticating: wrapAAD)
            return SymmetricKey(data: plain)
        } catch {
            throw Error.authenticationFailed
        }
    }

    static let wrapAAD = Data("notes/v1/keyring/password".utf8)
}

extension KeyringBlob {
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    init(decoded data: Data) throws {
        self = try JSONDecoder().decode(KeyringBlob.self, from: data)
    }
}
