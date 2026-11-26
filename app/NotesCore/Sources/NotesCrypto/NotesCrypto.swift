import CommonCrypto
import CryptoKit
import Foundation

/// End-to-end encryption: a fixed random master key wraps each note
/// (AES-GCM, the note id as authenticated data); the password wraps the
/// master key (PBKDF2-HMAC-SHA256 then AES-GCM). The server and every
/// backup hold only blobs.
public enum NotesCrypto {
    static let noteFormatVersion: UInt8 = 0x01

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
        let aad = Data("notes/v1/note/".utf8) + Data(id.utf8)
        return Data([noteFormatVersion]) + (try sealBox(Data(text.utf8), key: key, aad: aad))
    }

    public static func decryptNote(_ blob: Data, id: String, key: SymmetricKey) throws -> String {
        guard blob.first == noteFormatVersion else {
            throw Error.unsupportedBlobFormat
        }
        let aad = Data("notes/v1/note/".utf8) + Data(id.utf8)
        return String(decoding: try openBox(blob.dropFirst(), key: key, aad: aad), as: UTF8.self)
    }

    /// Lets a device tell that its Keychain key is not the current one
    /// without trying to decrypt a note.
    public static func keyID(for key: SymmetricKey) -> String {
        let digest = SHA256.hash(data: Data("notes/v1/key-id".utf8) + key.withUnsafeBytes(Data.init))
        return Data(digest.prefix(8)).map { String(format: "%02x", $0) }.joined()
    }

    /// OWASP's minimum for PBKDF2-HMAC-SHA256 is 600,000 iterations; the
    /// count travels inside the keyring blob, so a later raise needs no
    /// format change. The public default arguments repeat the literal because
    /// a default argument cannot reference an internal symbol.
    static let pbkdf2Iterations = 600_000

    static func deriveKey(password: Data, salt: Data, iterations: Int) throws -> SymmetricKey {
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

    /// A salt from the system's random source; its failure is reported as
    /// kdfFailed.
    static func randomBytes(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw Error.kdfFailed(status)
        }
        return Data(bytes)
    }

    /// A combined AES-GCM box of `plain` under `key`, bound to `aad`.
    static func sealBox(_ plain: Data, key: SymmetricKey, aad: Data) throws -> Data {
        let sealed = try AES.GCM.seal(plain, using: key, authenticating: aad)
        guard let combined = sealed.combined else {
            throw Error.authenticationFailed
        }
        return combined
    }

    /// Opens a combined AES-GCM box; any failure is authenticationFailed.
    static func openBox(_ combined: Data, key: SymmetricKey, aad: Data) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw Error.authenticationFailed
        }
    }
}
