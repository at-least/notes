public import CryptoKit
public import Foundation
public import NotesLog

/// A locked note as a device keeps it: a format byte, a salt, the iteration count, the note's own key wrapped under the
/// password, and the text sealed under that key. On the wire it is sealed once more (`encryptLockedNote`).
///
/// No blob on the wire begins with either format byte.
public struct LockedNote: Sendable, Equatable, NotShown {
  enum Form: UInt8 {
    case note = 0x03
    /// What another device locked, kept beside the note it was met in.
    case conflictCopy = 0x04
  }

  /// For the store's column.
  public let bytes: Data
  let form: Form

  /// Reads the store's column back, or the inside of a blob from the server. The rest is read as the note is opened, where a
  /// form this build does not know refuses the password.
  public init(bytes: Data) throws {
    guard let form = bytes.first.flatMap(Form.init) else {
      throw NotesCrypto.Error.unsupportedBlobFormat(
        found: NotesCrypto.formatByte(of: bytes), reads: "0x03 or 0x04")
    }
    (self.bytes, self.form) = (bytes, form)
  }

  fileprivate init(_ key: LockedNoteKey, box: Data) {
    (bytes, form) = (Data([key.form.rawValue]) + key.header + box, key.form)
  }

  public var isConflictCopy: Bool { form == .conflictCopy }

  /// The salt, the iteration count and the wrapped key: an edit and a conflict copy keep it, a lock under another password
  /// has another.
  public var wrap: Data { Data(bytes.dropFirst().prefix(NotesCrypto.lockedHeaderLength)) }

  /// The same lock for a new note: it opens with the password this one was locked with.
  public func asConflictCopy() -> LockedNote {
    LockedNote(form: .conflictCopy, rest: bytes.dropFirst())
  }

  private init(form: Form, rest: Data) {
    (bytes, self.form) = (Data([form.rawValue]) + rest, form)
  }
}

/// The key a locked note's text is sealed under, with the wrap that gives it back to who has the password: an edit is
/// sealed under it with no derivation.
public struct LockedNoteKey: Sendable, Equatable, NotShown {
  let form: LockedNote.Form
  let symmetricKey: SymmetricKey
  /// The salt, the iteration count and the wrapped key.
  let header: Data
}

extension NotesCrypto {
  private static let lockedBlobFormatVersion: UInt8 = 0x02
  static let saltLength = 16
  static let lockedIterationsLength = 4
  private static let gcmNonceLength = 12
  private static let noteKeyLength = 32
  private static let gcmTagLength = 16
  static let lockedWrapLength = gcmNonceLength + noteKeyLength + gcmTagLength
  static let lockedHeaderLength = saltLength + lockedIterationsLength + lockedWrapLength
  private static let lockedKeyAAD = Data("notes/v1/locked/key".utf8)
  private static let lockedTextAAD = Data("notes/v1/locked/text".utf8)

  /// The key of a note that is locked now.
  public static func makeLockedNoteKey(password: Password) throws -> LockedNoteKey {
    try makeLockedNoteKey(password: password, form: .note, iterations: pbkdf2Iterations)
  }

  /// The key that `locked` is sealed anew under for another password: a conflict copy stays one.
  public static func makeLockedNoteKey(password: Password, toReseal locked: LockedNote) throws
    -> LockedNoteKey
  {
    try makeLockedNoteKey(password: password, form: locked.form, iterations: pbkdf2Iterations)
  }

  static func makeLockedNoteKey(password: Password, form: LockedNote.Form, iterations: Int) throws
    -> LockedNoteKey
  {
    let salt = freshSalt()
    let noteKey = SymmetricKey(size: .bits256)
    let wrapped = try seal(
      bytes(of: noteKey), password: password, salt: salt, iterations: iterations, aad: lockedKeyAAD)
    return LockedNoteKey(
      form: form, symmetricKey: noteKey, header: salt + bigEndianUInt32(iterations) + wrapped)
  }

  public static func sealLockedNote(_ text: String, key: LockedNoteKey) throws -> LockedNote {
    LockedNote(key, box: try seal(Data(text.utf8), key: key.symmetricKey, aad: lockedTextAAD))
  }

  public static func unlockLockedNote(_ locked: LockedNote, password: Password) throws -> (
    text: String, key: LockedNoteKey
  ) {
    let (header, box) = try parts(of: locked)
    let iterationsStart = saltLength
    let wrapStart = iterationsStart + lockedIterationsLength
    let noteKey = SymmetricKey(
      data: try open(
        header.subdata(in: wrapStart..<lockedHeaderLength), password: password,
        salt: header.subdata(in: 0..<iterationsStart),
        iterations: bigEndianUInt32Value(header.subdata(in: iterationsStart..<wrapStart)),
        aad: lockedKeyAAD))
    let text = String(decoding: try open(box, key: noteKey, aad: lockedTextAAD), as: UTF8.self)
    return (text, LockedNoteKey(form: locked.form, symmetricKey: noteKey, header: header))
  }

  private static func parts(of locked: LockedNote) throws -> (header: Data, box: Data) {
    let rest = Data(locked.bytes.dropFirst())
    guard rest.count >= lockedHeaderLength else {
      throw Error.unsupportedBlobFormat(
        found: "a locked note of \(locked.bytes.count) bytes",
        reads: "\(1 + lockedHeaderLength) bytes or more")
    }
    return (Data(rest.prefix(lockedHeaderLength)), Data(rest.dropFirst(lockedHeaderLength)))
  }

  // MARK: On the wire

  /// The blob the server keeps: under the master key as a text's is, so that the server neither moves it to another note
  /// nor changes it unseen.
  public static func encryptLockedNote(_ locked: LockedNote, id: String, key: SymmetricKey) throws
    -> Data
  {
    Data([lockedBlobFormatVersion]) + (try seal(locked.bytes, key: key, aad: lockedBlobAAD(id)))
  }

  public static func decryptLockedNote(_ blob: Data, id: String, key: SymmetricKey) throws
    -> LockedNote
  {
    guard isLockedNote(blob) else {
      throw Error.unsupportedBlobFormat(found: formatByte(of: blob), reads: "0x02")
    }
    return try LockedNote(bytes: try open(blob.dropFirst(), key: key, aad: lockedBlobAAD(id)))
  }

  /// Whether a blob of the server's is a locked note's.
  public static func isLockedNote(_ blob: Data) -> Bool {
    blob.first == lockedBlobFormatVersion
  }

  private static func lockedBlobAAD(_ id: String) -> Data {
    Data("notes/v1/locked-note/".utf8) + Data(id.utf8)
  }

  private static func bigEndianUInt32(_ value: Int) -> Data {
    // The value outlives the call, and Data($0) copies its bytes
    withUnsafeBytes(of: UInt32(value).bigEndian) { unsafe Data($0) }
  }

  static func bigEndianUInt32Value(_ bytes: Data) -> Int {
    bytes.reduce(0) { ($0 << 8) | Int($1) }
  }
}
