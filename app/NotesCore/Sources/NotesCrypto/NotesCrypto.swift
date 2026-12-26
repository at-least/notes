import CommonCrypto
public import CryptoKit
public import Foundation
public import NotesLog

public enum NotesCrypto: Sendable {
  private static let noteFormatVersion: UInt8 = 0x01

  public enum Error: ErrorForTheLog, Equatable {
    /// A form that this build does not read, or a damaged one: what was found, and what this build reads in its place.
    case unsupportedBlobFormat(found: LogLine, reads: LogLine)
    case authenticationFailed
    case kdfFailed(Int32)

    public var lineInTheLog: LogLine {
      switch self {
      case .unsupportedBlobFormat(let found, let reads):
        "unsupportedBlobFormat: found \(found), and this build reads \(reads)"
      case .authenticationFailed: "authenticationFailed"
      case .kdfFailed(let status): "kdfFailed: CommonCrypto's status \(status)"
      }
    }
  }

  public static func makeMasterKey() -> SymmetricKey {
    SymmetricKey(size: .bits256)
  }

  public static func encryptNote(_ text: String, id: String, key: SymmetricKey) throws -> Data {
    Data([noteFormatVersion]) + (try seal(Data(text.utf8), key: key, aad: noteAAD(id)))
  }

  public static func decryptNote(_ blob: Data, id: String, key: SymmetricKey) throws -> String {
    guard blob.first == noteFormatVersion else {
      throw Error.unsupportedBlobFormat(found: "\(formatByteOf: blob)", reads: "0x01")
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

  /// The most rounds that are derived. A count far above this build's own is a damaged one, and up to the 4,294,967,295
  /// that it can say, a derivation holds a processor for minutes and nothing ends it.
  static let mostIterationsRead = 20 * pbkdf2Iterations

  /// The bytes that a password's key is derived from: its UTF-8 in Unicode's normal form C, as keyboards differ in how they
  /// give an accent, and there is no way back to notes whose key was made of the other spelling. Nothing else of it is
  /// changed. Another form here opens nothing that was made before (`aPasswordsKeyIsThatOfItsFormCAndNeverAnother`).
  ///
  /// The accents are parted first: a letter that Foundation parts and does not put together again (three of Unicode 16, on
  /// macOS 27.3) would else have one key whole and another in its parts.
  static func bytes(ofPassword password: Password) -> Data {
    Data(
      password.text.decomposedStringWithCanonicalMapping.precomposedStringWithCanonicalMapping.utf8)
  }

  static func deriveKey(password: Password, salt: Data, iterations: Int) throws -> SymmetricKey {
    guard (1...mostIterationsRead).contains(iterations), let rounds = UInt32(exactly: iterations)
    else {
      throw Error.unsupportedBlobFormat(
        found: "\(iterations) rounds of PBKDF2", reads: "1 to \(mostIterationsRead)")
    }
    let password = bytes(ofPassword: password)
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
      stopTheProgram("AES.GCM.seal with its default nonce gave a box with no combined form")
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
    _ secret: Data, password: Password, salt: Data, iterations: Int, aad: Data
  ) throws -> Data {
    let wrappingKey = try deriveKey(password: password, salt: salt, iterations: iterations)
    return try seal(secret, key: wrappingKey, aad: aad)
  }

  static func open(
    _ sealed: Data, password: Password, salt: Data, iterations: Int, aad: Data
  ) throws -> Data {
    let wrappingKey = try deriveKey(password: password, salt: salt, iterations: iterations)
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
