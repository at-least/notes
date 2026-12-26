public import CryptoKit
import Foundation
public import NotesLog

extension LogLine.Interpolation {
  /// The key's name (`NotesCrypto.keyID`), which stands in the keyring in the clear, and nothing of the key.
  public mutating func appendInterpolation(idOf key: SymmetricKey) {
    append(words: NotesCrypto.keyID(for: key))
  }

  /// The first byte of a blob or of a locked note, which names its format in the clear, and nothing behind it.
  mutating func appendInterpolation(formatByteOf bytes: Data) {
    append(
      words: bytes.first.map { "the format byte 0x" + Data([$0]).hexEncoded.uppercased() }
        ?? "no byte")
  }

  /// The name of a field, which this module spells.
  mutating func appendInterpolation(_ field: KeyringBlob.CodingKeys) {
    append(words: field.rawValue)
  }

  /// The name of a KDF, which the keyring holds in the clear beside what is sealed under it: 1 to 40 characters of a-z, 0-9
  /// and the dash. The keyring comes from the server, which is sent no password, and a text of another form is not shown.
  mutating func appendInterpolation(kdf name: String) {
    let isAName =
      (1...40).contains(name.utf8.count)
      && name.utf8.allSatisfy { byte in
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
          || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "-")
      }
    if isAName {
      append(words: "\"\(name)\"")
    } else {
      appendInterpolation(lengthOf: name)
      append(words: " that is no KDF's name")
    }
  }
}
