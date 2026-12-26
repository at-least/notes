public import CryptoKit
public import NotesLog

extension LogLine.Interpolation {
  /// The key's name (`NotesCrypto.keyID`), which stands in the keyring in the clear, and nothing of the key.
  public mutating func appendInterpolation(idOf key: SymmetricKey) {
    append(words: NotesCrypto.keyID(for: key))
  }
}

/// Its words quote a format byte, a length, and of a keyring the name of a field or the first scalars of `kdf`, which it holds
/// in the clear.
extension NotesCrypto.Error: ErrorForTheLog {}
