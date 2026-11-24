import CommonCrypto
import CryptoKit
import Foundation

/// End-to-end encryption per PLAN.md: a fixed random master key wraps each
/// note (AES-GCM, the note id as authenticated data); the password and the
/// recovery code each wrap the master key (PBKDF2-HMAC-SHA256 then AES-GCM).
/// The server and every backup hold only blobs.
public enum NotesCrypto {
    /// Byte before every note blob, so a future format change is detectable.
    static let noteFormatVersion: UInt8 = 0x01

    public enum Error: Swift.Error, Equatable {
        case unsupportedBlobFormat
        case authenticationFailed
        case badRecoveryCode
        case kdfFailed(Int32)
    }

    /// v1 has no rotation; the fixed key is generated once per keyring.
    public static func generateMasterKey() -> SymmetricKey {
        SymmetricKey(size: .bits256)
    }

    /// Encrypts the note text: format byte, then the combined AES-GCM box
    /// (nonce, ciphertext, tag) with the note id as authenticated data, so a
    /// blob moved to another note or id fails to open.
    public static func encryptNote(_ text: String, id: String, key: SymmetricKey) throws -> Data {
        let aad = Data("notes/v1/note/".utf8) + Data(id.utf8)
        let sealed = try AES.GCM.seal(Data(text.utf8), using: key, authenticating: aad)
        guard let combined = sealed.combined else {
            throw Error.authenticationFailed
        }
        return Data([noteFormatVersion]) + combined
    }

    public static func decryptNote(_ blob: Data, id: String, key: SymmetricKey) throws -> String {
        guard blob.first == noteFormatVersion else {
            throw Error.unsupportedBlobFormat
        }
        let aad = Data("notes/v1/note/".utf8) + Data(id.utf8)
        do {
            let sealed = try AES.GCM.SealedBox(combined: blob.dropFirst())
            let plain = try AES.GCM.open(sealed, using: key, authenticating: aad)
            return String(decoding: plain, as: UTF8.self)
        } catch {
            // Wrong key, wrong id, tampered blob: the caller treats them all
            // the same way.
            throw Error.authenticationFailed
        }
    }

    /// key_id lets a device tell that its Keychain key is not the current one
    /// without trying to decrypt a note (PLAN.md, Stale key).
    public static func keyID(for key: SymmetricKey) -> String {
        let digest = SHA256.hash(data: Data("notes/v1/key-id".utf8) + key.withUnsafeBytes(Data.init))
        return Data(digest.prefix(8)).map { String(format: "%02x", $0) }.joined()
    }

    /// PBKDF2-HMAC-SHA256, 32-byte output. OWASP's minimum for this choice is
    /// 600,000 iterations; the count travels inside the keyring blob, so a
    /// later raise needs no format change. The password is bytes, not a
    /// string: recovery codes arrive as their canonical 20 bytes.
    public static func deriveKey(password: Data, salt: Data, iterations: Int) throws -> SymmetricKey {
        var output = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBytes { passwordBuffer -> Int32 in
            salt.withUnsafeBytes { saltBuffer -> Int32 in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self), password.count,
                    saltBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(iterations),
                    &output, output.count
                )
            }
        }
        guard status == kCCSuccess else {
            throw Error.kdfFailed(status)
        }
        return SymmetricKey(data: output)
    }
}
