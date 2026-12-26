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
  /// Nil for a form that this build does not know, a newer one's: the note is kept as it came, byte for byte, and what
  /// would open it, seal it anew or write into its bytes refuses it or leaves it.
  private let form: Form?

  /// Reads the store's column back, or the inside of a blob from the server. What they hold is read as the note is opened.
  public init(bytes: Data) {
    (self.bytes, form) = (bytes, bytes.first.flatMap(Form.init))
  }

  fileprivate init(_ key: LockedNoteKey, box: Data) {
    (bytes, form) = (Data([key.form.rawValue]) + key.header + box, key.form)
  }

  public var isConflictCopy: Bool { form == .conflictCopy }

  /// Whether this build knows the form, so that a password can open the note.
  public var isOfAKnownForm: Bool { form != nil }

  func knownForm() throws(NotesCrypto.Error) -> Form {
    guard let form else {
      throw .unsupportedBlobFormat(
        found: NotesCrypto.formatByte(of: bytes), reads: "0x03 or 0x04")
    }
    return form
  }

  /// The salt, the iteration count and the wrapped key: an edit and a conflict copy keep it, a lock under another password
  /// has another. Where the form is not known, nothing says which bytes those are, and it is all of them.
  public var wrap: Data {
    isOfAKnownForm ? Data(bytes.dropFirst().prefix(NotesCrypto.lockedHeaderLength)) : bytes
  }

  /// The same lock for a new note: it opens with the password this one was locked with. One of a form that is not known has
  /// the same bytes there, as its format byte says how the others are read.
  public func asConflictCopy() -> LockedNote {
    isOfAKnownForm ? LockedNote(form: .conflictCopy, rest: bytes.dropFirst()) : self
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

  /// The one that each note sealed under this key has (`LockedNote.wrap`).
  public var wrap: Data { header }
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
    try makeLockedNoteKey(
      password: password, form: locked.knownForm(), iterations: pbkdf2Iterations)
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
    let form = try locked.knownForm()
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
    return (text, LockedNoteKey(form: form, symmetricKey: noteKey, header: header))
  }

  /// The text of `locked` where it is sealed under `key`; it throws `authenticationFailed` where it is not.
  public static func text(of locked: LockedNote, under key: LockedNoteKey) throws -> String {
    _ = try locked.knownForm()
    let box = try parts(of: locked).box
    return String(
      decoding: try open(box, key: key.symmetricKey, aad: lockedTextAAD), as: UTF8.self)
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

  /// Of whatever form the note is that the envelope holds. One that holds no byte has no note in it.
  public static func decryptLockedNote(_ blob: Data, id: String, key: SymmetricKey) throws
    -> LockedNote
  {
    guard isLockedNote(blob) else {
      throw Error.unsupportedBlobFormat(found: formatByte(of: blob), reads: "0x02")
    }
    let inside = try open(blob.dropFirst(), key: key, aad: lockedBlobAAD(id))
    guard !inside.isEmpty else {
      throw Error.unsupportedBlobFormat(found: formatByte(of: inside), reads: "a locked note")
    }
    return LockedNote(bytes: inside)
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
