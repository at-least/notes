import CommonCrypto
public import CryptoKit
public import Foundation

public enum NotesCrypto: Sendable {
  private static let noteFormatVersion: UInt8 = 0x01

  public enum Error: Swift.Error, Equatable {
    case unsupportedBlobFormat
    case authenticationFailed
    case kdfFailed(Int32)
  }

  public static func makeMasterKey() -> SymmetricKey {
    SymmetricKey(size: .bits256)
  }

  public static func encryptNote(_ text: String, id: String, key: SymmetricKey) throws -> Data {
    Data([noteFormatVersion]) + (try seal(Data(text.utf8), key: key, aad: noteAAD(id)))
  }

  public static func decryptNote(_ blob: Data, id: String, key: SymmetricKey) throws -> String {
    guard blob.first == noteFormatVersion else {
      throw Error.unsupportedBlobFormat
    }
    return String(decoding: try open(blob.dropFirst(), key: key, aad: noteAAD(id)), as: UTF8.self)
  }

  private static func noteAAD(_ id: String) -> Data {
    Data("notes/v1/note/".utf8) + Data(id.utf8)
  }

  /// The key's bytes as a Data of their own.
  public static func bytes(of key: SymmetricKey) -> Data {
    // withUnsafeBytes copies the key's bytes, and the copy outlives the call
    unsafe key.withUnsafeBytes(Data.init)
  }

  public static func keyID(for key: SymmetricKey) -> String {
    let keyBytes = bytes(of: key)
    let digest = SHA256.hash(data: Data("notes/v1/key-id".utf8) + keyBytes)
    return Data(digest.prefix(8)).hexEncoded
  }

  static let pbkdf2Iterations = 600_000

  static func deriveKey(password: Data, salt: Data, iterations: Int) throws -> SymmetricKey {
    guard let rounds = UInt32(exactly: iterations), rounds > 0 else {
      throw Error.unsupportedBlobFormat
    }
    var output = [UInt8](repeating: 0, count: 32)
    // password, salt and output outlive the call, which reads the first two and fills the third
    let status = unsafe password.withUnsafeBytes { passwordBuffer -> Int32 in
      unsafe salt.withUnsafeBytes { saltBuffer -> Int32 in
        unsafe CCKeyDerivationPBKDF(
          CCPBKDFAlgorithm(kCCPBKDF2),
          unsafe passwordBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self), password.count,
          unsafe saltBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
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

  /// Returns 16 random bytes, drawn as a key: that is how CryptoKit reads the system generator, with no status to
  /// fail on.
  static func freshSalt() -> Data {
    bytes(of: SymmetricKey(size: .bits128))
  }

  static func seal(_ plain: Data, key: SymmetricKey, aad: Data) throws -> Data {
    let sealed = try AES.GCM.seal(plain, using: key, authenticating: aad)
    guard let combined = sealed.combined else {
      preconditionFailure("AES.GCM.seal's default 12-byte nonce always has a combined form")
    }
    return combined
  }

  static func open(_ combined: Data, key: SymmetricKey, aad: Data) throws -> Data {
    do {
      let box = try AES.GCM.SealedBox(combined: combined)
      return try AES.GCM.open(box, using: key, authenticating: aad)
    } catch {
      throw Error.authenticationFailed
    }
  }

  static func seal(
    _ secret: Data, password: String, salt: Data, iterations: Int, aad: Data
  ) throws -> Data {
    let wrappingKey = try deriveKey(
      password: Data(password.utf8), salt: salt, iterations: iterations)
    return try seal(secret, key: wrappingKey, aad: aad)
  }

  static func open(
    _ sealed: Data, password: String, salt: Data, iterations: Int, aad: Data
  ) throws -> Data {
    let wrappingKey = try deriveKey(
      password: Data(password.utf8), salt: salt, iterations: iterations)
    return try open(sealed, key: wrappingKey, aad: aad)
  }
}

extension Data {
  var hexEncoded: String {
    let digits = Array("0123456789abcdef")
    return reduce(into: "") { text, byte in
      text += String(digits[Int(byte >> 4)]) + String(digits[Int(byte & 15)])
    }
  }
}
