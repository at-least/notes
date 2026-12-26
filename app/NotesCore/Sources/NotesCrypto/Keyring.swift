public import CryptoKit
public import Foundation
import NotesLog

/// The stored keyring's JSON: every key is spelled in CodingKeys, so a renamed property leaves the stored names alone.
struct KeyringBlob: Codable, NotShown {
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

  public static func makeKeyring(masterKey: SymmetricKey, password: Password) throws -> Data {
    try makeKeyring(masterKey: masterKey, password: password, iterations: pbkdf2Iterations)
  }

  static func makeKeyring(
    masterKey: SymmetricKey, password: Password, iterations: Int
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

  public static func unwrapKeyring(_ keyringBlob: Data, password: Password) throws -> SymmetricKey {
    let keyring = try KeyringBlob(decoded: keyringBlob)
    return SymmetricKey(
      data: try open(
        keyring.sealed, password: password, salt: keyring.salt, iterations: keyring.iterations,
        aad: keyringAAD))
  }

  public static func changePassword(
    ofKeyring keyringBlob: Data, currentPassword: Password, newPassword: Password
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

  /// The most bytes of a keyring that is decoded, many times what one takes: the names in it are hashed then, which takes
  /// the square of the length of a run of accents, and nobody vouches for them before a password opens the keyring.
  private static let mostBytesRead = 4096

  /// How much of a text that the keyring holds an error shows, in Unicode scalars, as a character has no greatest length.
  private static let mostShown = 40

  fileprivate init(decoded blob: Data) throws {
    guard blob.count <= Self.mostBytesRead else {
      throw NotesCrypto.Error.unsupportedBlobFormat(
        found: "a keyring of \(blob.count) bytes", reads: "at most \(Self.mostBytesRead) bytes")
    }
    let keyring: KeyringBlob
    do {
      keyring = try JSONDecoder().decode(KeyringBlob.self, from: blob)
    } catch {
      throw NotesCrypto.Error.unsupportedBlobFormat(
        found: "a keyring \(Self.damage(error))",
        reads: "a JSON object of format, keyID, kdf, iterations, salt and sealed")
    }
    guard keyring.format == NotesCrypto.keyringFormatVersion else {
      throw NotesCrypto.Error.unsupportedBlobFormat(
        found: "a keyring of format \(keyring.format)",
        reads: "\(NotesCrypto.keyringFormatVersion)")
    }
    guard keyring.kdf == Self.kdfName else {
      let shown = keyring.kdf.unicodeScalars.prefix(Self.mostShown)
      throw NotesCrypto.Error.unsupportedBlobFormat(
        found: "the kdf \"\(String(shown))\(shown.endIndex < keyring.kdf.endIndex ? "…" : "")\"",
        reads: "\"\(Self.kdfName)\"")
    }
    self = keyring
  }

  /// The field that did not decode, by its name alone: the decoder's own words may quote what the keyring holds.
  private static func damage(_ error: any Error) -> String {
    switch error {
    case DecodingError.keyNotFound(let field, _):
      "without \(field.stringValue)"
    case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context),
      DecodingError.dataCorrupted(let context):
      context.codingPath.last.map { "whose \($0.stringValue) is of another kind" }
        ?? "that is no JSON object"
    default:
      "that did not decode"
    }
  }
}
