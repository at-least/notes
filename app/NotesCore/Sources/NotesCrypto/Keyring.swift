import CryptoKit
import Foundation

/// The wrap the secret belongs to. The authenticated data differs, so a
/// password wrap cannot be opened with the recovery code or the reverse.
public enum WrapKind: String {
    case password
    case recovery
}

struct KeyringBlob: Codable {
    struct Wrap: Codable {
        let salt: Data
        let sealed: Data
    }
    struct Wraps: Codable {
        let password: Wrap
        let recovery: Wrap
    }
    let format: Int
    let keyID: String
    let kdf: String
    let iterations: Int
    let wraps: Wraps
}

extension NotesCrypto {
    public static let defaultIterations = 600_000

    /// Builds the keyring blob the server stores (opaque to it): the master
    /// key sealed once per secret, each with its own salt. The recovery code
    /// is shown to the user before this is uploaded (PLAN.md, First device).
    public static func makeKeyring(
        masterKey: SymmetricKey, password: String, recoveryCode: String,
        iterations: Int = defaultIterations
    ) throws -> Data {
        try KeyringBlob(
            format: 1,
            keyID: keyID(for: masterKey),
            kdf: "pbkdf2-sha256",
            iterations: iterations,
            wraps: KeyringBlob.Wraps(
                password: try wrap(masterKey: masterKey, secret: password, kind: .password, iterations: iterations),
                recovery: try wrap(masterKey: masterKey, secret: recoveryCode, kind: .recovery, iterations: iterations)
            )
        ).encoded()
    }

    /// Unwraps the master key with the password or the recovery code. Throws
    /// authenticationFailed when the secret is wrong or the blob was tampered
    /// with; the caller must treat both the same way.
    public static func unwrapKeyring(_ keyringData: Data, secret: String, kind: WrapKind) throws -> SymmetricKey {
        let keyring = try KeyringBlob(decoded: keyringData)
        let chosen = kind == .password ? keyring.wraps.password : keyring.wraps.recovery
        return try unseal(chosen, secret: secret, kind: kind, iterations: keyring.iterations)
    }

    /// The key_id carried in a keyring blob, for the staleness check every
    /// sync does before push (PLAN.md, Stale key).
    public static func keyringKeyID(_ keyringData: Data) throws -> String {
        try KeyringBlob(decoded: keyringData).keyID
    }

    /// Change Password (and the forgot-password path): unwraps with the given
    /// secret — the wrong one throws and nothing is produced — then replaces
    /// only wraps.password with a new salt and sealed box. Other devices are
    /// unaffected: they hold the master key (PLAN.md, Change Password).
    public static func changePassword(
        _ keyringData: Data, unlockSecret: String, kind: WrapKind, newPassword: String,
        iterations: Int = defaultIterations
    ) throws -> Data {
        let keyring = try KeyringBlob(decoded: keyringData)
        let masterKey = try unwrapKeyring(keyringData, secret: unlockSecret, kind: kind)
        let updated = try KeyringBlob(
            format: keyring.format,
            keyID: keyring.keyID,
            kdf: keyring.kdf,
            iterations: iterations,
            wraps: KeyringBlob.Wraps(
                password: try wrap(masterKey: masterKey, secret: newPassword, kind: .password, iterations: iterations),
                recovery: keyring.wraps.recovery
            )
        )
        return try updated.encoded()
    }

    /// The bytes a wrap's secret enters the KDF as: the password's UTF-8, or
    /// the recovery code's canonical 20 bytes (typed input normalized: case,
    /// spaces and dashes ignored, lookalike letters mapped).
    static func secretData(_ secret: String, kind: WrapKind) throws -> Data {
        kind == .password ? Data(secret.utf8) : try recoveryCodeBytes(from: secret)
    }

    static func wrap(masterKey: SymmetricKey, secret: String, kind: WrapKind, iterations: Int) throws -> KeyringBlob.Wrap {
        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, 16, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw Error.kdfFailed(Int32(status))
        }
        let wrappingKey = try deriveKey(password: secretData(secret, kind: kind), salt: salt, iterations: iterations)
        let sealed = try AES.GCM.seal(
            masterKey.withUnsafeBytes(Data.init), using: wrappingKey, authenticating: aad(kind)
        )
        guard let combined = sealed.combined else {
            throw Error.authenticationFailed
        }
        return KeyringBlob.Wrap(salt: salt, sealed: combined)
    }

    static func unseal(_ chosen: KeyringBlob.Wrap, secret: String, kind: WrapKind, iterations: Int) throws -> SymmetricKey {
        let wrappingKey = try deriveKey(password: secretData(secret, kind: kind), salt: chosen.salt, iterations: iterations)
        do {
            let sealed = try AES.GCM.SealedBox(combined: chosen.sealed)
            let plain = try AES.GCM.open(sealed, using: wrappingKey, authenticating: aad(kind))
            return SymmetricKey(data: plain)
        } catch {
            throw Error.authenticationFailed
        }
    }

    static func aad(_ kind: WrapKind) -> Data {
        Data("notes/v1/keyring/".utf8) + Data(kind.rawValue.utf8)
    }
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
