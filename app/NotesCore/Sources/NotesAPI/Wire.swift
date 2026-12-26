import Foundation

/// An answer of the server's that this app did not take, and why: what its line in the log shows of it.
public enum RefusedAnswer: Error, Equatable, Sendable, CustomStringConvertible {
  /// The reading was stopped once more than `most` bytes of the body had come.
  case tooLarge(most: Int, came: Int)
  /// A field has another form than the contract gives it. `found` is as much of what it held as a log line takes.
  case field(String, found: String, wanted: String)

  /// How much of a text of the server's is shown, in Unicode scalars: a single character has no greatest length.
  private static let mostShown = 40

  static func field(_ name: String, held text: String, wanted: String) -> Self {
    let shown = text.unicodeScalars.prefix(mostShown)
    let isCut = shown.endIndex < text.endIndex
    return .field(name, found: "\"\(String(shown))\"\(isCut ? " and more" : "")", wanted: wanted)
  }

  public var description: String {
    switch self {
    case .tooLarge(let most, let came):
      "the body of an answer is to have at most \(most) bytes, and \(came) had come when its reading was stopped"
    case .field(let name, let found, let wanted):
      "the field \(name) held \(found), and is to hold \(wanted)"
    }
  }
}

/// Looks at the length and the form of a text that the server sent, byte by byte and before anything hashes or compares it:
/// Swift brings a String to one Unicode form for either, which takes the square of the length of a run of accents (PLAN.md,
/// Assumptions).
public enum WireForm: Sendable {
  /// The place of a field in an answer, as `notes[3].id`.
  static func name(of key: any CodingKey, at path: [any CodingKey]) -> String {
    (path + [key]).reduce(into: "") { name, key in
      if let index = key.intValue {
        name += "[\(index)]"
      } else {
        name += (name.isEmpty ? "" : ".") + key.stringValue
      }
    }
  }

  public static let epoch = "an epoch, 1 to 32 characters of a-z and 0-9"

  public static func isEpoch(_ text: String) -> Bool {
    (1...32).contains(text.utf8.count) && text.utf8.allSatisfy(isLowercaseOrDigit)
  }

  static func epoch(_ text: String, in field: String) throws(RefusedAnswer) -> String {
    guard isEpoch(text) else { throw .field(field, held: text, wanted: epoch) }
    return text
  }

  /// `^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$`, as the server takes one.
  public static func isNoteID(_ text: String) -> Bool {
    let dashes = [8, 13, 18, 23]
    return text.utf8.count == 36
      && text.utf8.enumerated().allSatisfy { place, byte in
        dashes.contains(place) ? byte == UInt8(ascii: "-") : isLowercaseHex(byte)
      }
  }

  static func noteID(_ text: String, in field: String) throws(RefusedAnswer) -> String {
    guard isNoteID(text) else {
      throw .field(field, held: text, wanted: "a note's id, a lowercase UUID")
    }
    return text
  }

  private static func isLowercaseOrDigit(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || isDigit(byte)
  }

  private static func isLowercaseHex(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte) || isDigit(byte)
  }

  private static func isDigit(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
  }

  /// An answer's body with nothing in it but ASCII, as every answer of the contract is: any other byte, and the backslash of
  /// a `\u` escape, is written out (`<CC>`, `\\u0301`).
  ///
  /// `JSONDecoder` hashes each name of an object as it reads it, before any code of this module sees one. Written out, a
  /// name costs what its length does, and the field it stands in is refused for its form, with what it held.
  static func asciiAlone(_ body: Data) -> Data {
    guard hasMoreThanASCII(body) else { return body }
    var written = Data()
    written.reserveCapacity(body.count)
    var isAfterBackslash = false
    for byte in body {
      if !isASCII(byte) {
        let hex = String(byte, radix: 16, uppercase: true)
        written.append(contentsOf: "<\(hex.utf8.count == 1 ? "0" : "")\(hex)>".utf8)
        isAfterBackslash = false
        continue
      }
      if isAfterBackslash, byte == UInt8(ascii: "u") { written.append(UInt8(ascii: "\\")) }
      written.append(byte)
      isAfterBackslash = !isAfterBackslash && byte == UInt8(ascii: "\\")
    }
    return written
  }

  /// A byte of 0 is none: a body that has them is one that the decoder takes for UTF-16.
  private static func isASCII(_ byte: UInt8) -> Bool { (0x01...0x7F).contains(byte) }

  private static func hasMoreThanASCII(_ body: Data) -> Bool {
    var isAfterBackslash = false
    for byte in body {
      if !isASCII(byte) || (isAfterBackslash && byte == UInt8(ascii: "u")) { return true }
      isAfterBackslash = !isAfterBackslash && byte == UInt8(ascii: "\\")
    }
    return false
  }
}
