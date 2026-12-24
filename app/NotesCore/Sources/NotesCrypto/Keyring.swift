public import CryptoKit
public import Foundation

/// The stored keyring's JSON: every key is spelled in CodingKeys, so a renamed property leaves the stored names alone.
struct KeyringBlob: Codable {
  let format: Int
  let keyID: String
  let kdf: String
  let iterations: Int
  let salt: Data
  let sealed: Data

  enum CodingKeys: String, CodingKey {
    case format = "format"
    case keyID = "keyID"
    case kdf = "kdf"
    case iterations = "iterations"
    case salt = "salt"
    case sealed = "sealed"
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
    let salt = freshSalt()
    return try KeyringBlob(
      format: keyringFormatVersion,
      keyID: keyID(for: masterKey),
      kdf: KeyringBlob.kdfName,
      iterations: iterations,
      salt: salt,
      sealed: try seal(
        bytes(of: masterKey), password: password, salt: salt, iterations: iterations,
        aad: keyringAAD)
    ).encoded()
  }

  public static func unwrapKeyring(_ keyringBlob: Data, password: String) throws -> SymmetricKey {
    let keyring = try KeyringBlob(decoded: keyringBlob)
    return SymmetricKey(
      data: try open(
        keyring.sealed, password: password, salt: keyring.salt, iterations: keyring.iterations,
        aad: keyringAAD))
  }

  public static func changePassword(
    ofKeyring keyringBlob: Data, currentPassword: String, newPassword: String
  ) throws -> Data {
    let masterKey = try unwrapKeyring(keyringBlob, password: currentPassword)
    return try makeKeyring(masterKey: masterKey, password: newPassword)
  }

  public static func keyringKeyID(_ keyringBlob: Data) throws -> String {
    try KeyringBlob(decoded: keyringBlob).keyID
  }

  private static let keyringAAD = Data("notes/v1/keyring/password".utf8)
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
