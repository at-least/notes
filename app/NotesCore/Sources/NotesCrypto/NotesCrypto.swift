import CommonCrypto
import CryptoKit
import Foundation

public enum NotesCrypto {
    private static let noteFormatVersion: UInt8 = 0x01

    public enum Error: Swift.Error, Equatable {
        case unsupportedBlobFormat
        case authenticationFailed
        case kdfFailed(Int32)
    }

    /// v1 has no rotation; the fixed key is generated once per keyring.
    public static func generateMasterKey() -> SymmetricKey {
        SymmetricKey(size: .bits256)
    }

    public static func encryptNote(_ text: String, id: String, key: SymmetricKey) throws -> Data {
        Data([noteFormatVersion]) + (try sealBox(Data(text.utf8), key: key, aad: noteAAD(id)))
    }

    public static func decryptNote(_ blob: Data, id: String, key: SymmetricKey) throws -> String {
        guard blob.first == noteFormatVersion else {
            throw Error.unsupportedBlobFormat
        }
        return String(decoding: try openBox(blob.dropFirst(), key: key, aad: noteAAD(id)), as: UTF8.self)
    }

    private static func noteAAD(_ id: String) -> Data {
        Data("notes/v1/note/".utf8) + Data(id.utf8)
    }

    /// Returns the key's identifier, 16 hex digits of a hash of the key.
    ///
    /// It lets a device tell that its Keychain key is not the current one
    /// without trying to decrypt a note.
    public static func keyID(for key: SymmetricKey) -> String {
        let digest = SHA256.hash(data: Data("notes/v1/key-id".utf8) + key.withUnsafeBytes(Data.init))
        return Data(digest.prefix(8)).hexEncoded
    }

    /// OWASP's minimum for PBKDF2-HMAC-SHA256 is 600,000 iterations; the
    /// count travels inside the keyring blob, so a later raise needs no
    /// format change.
    static let pbkdf2Iterations = 600_000

    static func deriveKey(password: Data, salt: Data, iterations: Int) throws -> SymmetricKey {
        // The count arrives in a blob the server holds: one PBKDF2 cannot
        // take is a damaged record.
        guard let rounds = UInt32(exactly: iterations), rounds > 0 else { throw Error.unsupportedBlobFormat }
        var output = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBytes { passwordBuffer -> Int32 in
            salt.withUnsafeBytes { saltBuffer -> Int32 in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self), password.count,
                    saltBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    rounds,
                    &output, output.count
                )
            }
        }
        guard status == kCCSuccess else {
            throw Error.kdfFailed(status)
        }
        return SymmetricKey(data: output)
    }

    /// SecRandomCopyBytes reports an OSStatus, so its failure shares the
    /// kdfFailed case.
    static func randomBytes(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw Error.kdfFailed(status)
        }
        return Data(bytes)
    }

    static func sealBox(_ plain: Data, key: SymmetricKey, aad: Data) throws -> Data {
        let sealed = try AES.GCM.seal(plain, using: key, authenticating: aad)
        guard let combined = sealed.combined else {
            throw Error.authenticationFailed
        }
        return combined
    }

    static func openBox(_ combined: Data, key: SymmetricKey, aad: Data) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw Error.authenticationFailed
        }
    }

    /// Seals bytes under the key a password derives with the salt kept
    /// beside the box: one path for the keyring wrap and the locked-note wrap.
    static func sealWithPassword(
        _ secret: Data, password: String, salt: Data, iterations: Int, aad: Data
    ) throws -> Data {
        let wrappingKey = try deriveKey(password: Data(password.utf8), salt: salt, iterations: iterations)
        return try sealBox(secret, key: wrappingKey, aad: aad)
    }

    static func openWithPassword(
        _ sealed: Data, password: String, salt: Data, iterations: Int, aad: Data
    ) throws -> Data {
        let wrappingKey = try deriveKey(password: Data(password.utf8), salt: salt, iterations: iterations)
        return try openBox(sealed, key: wrappingKey, aad: aad)
    }
}

extension Data {
    /// The bytes as lowercase hex.
    ///
    /// - Complexity: O(n) in the byte count.
    var hexEncoded: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
