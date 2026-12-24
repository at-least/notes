/// One start of the server, which numbers its saves under it (PLAN.md, "Server contract", Versions).
public struct Epoch: Hashable, Sendable {
  /// 1 to 32 characters of a-z and 0-9.
  public let text: String

  /// Takes a text of an epoch's form. The error does not hold the text, which may be a stranger's.
  public init(_ text: String) throws(NotAnEpoch) {
    // Its length first: what is compared or hashed as a text is then short
    guard (1...32).contains(text.utf8.count),
      text.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) })
    else { throw NotAnEpoch(length: text.utf8.count) }
    self.text = text
  }

  private init(madeOf bytes: [UInt8]) {
    let digits = Array("0123456789abcdef")
    text = String(bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] })
  }

  /// An epoch for a start of the server, 16 random bytes as hex: the rule on versions rests on no two starts having the
  /// same.
  public static func make() -> Epoch {
    var generator = SystemRandomNumberGenerator()
    return Epoch(madeOf: (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
  }
}

public struct NotAnEpoch: Error, Equatable, CustomStringConvertible {
  /// Of the text that was given, in bytes.
  let length: Int

  public var description: String {
    "an epoch is 1 to 32 characters of a-z and 0-9, and another text, of \(length) bytes, was given"
  }
}

extension Epoch: CustomStringConvertible {
  public var description: String { text }
}

extension Epoch: Codable {
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    do {
      try self.init(container.decode(String.self))
    } catch let error as NotAnEpoch {
      throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(error)")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(text)
  }
}

/// As a key of a dictionary it is a name in a JSON object.
extension Epoch: CodingKeyRepresentable {
  private struct Key: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }

  public var codingKey: any CodingKey { Key(stringValue: text) }

  public init?(codingKey: some CodingKey) {
    // Nil is what a dictionary's decoder takes for a key that is none, and it throws an error of its own for it
    try? self.init(codingKey.stringValue)
  }
}
