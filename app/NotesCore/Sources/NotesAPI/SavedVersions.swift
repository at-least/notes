import Foundation

/// What a content was made from (PLAN.md, "Server contract", Versions).
///
/// It has no `<` and is no integer literal, and it gives its numbers to nobody, so that versions of two databases do not
/// compile compared as numbers.
public struct SavedVersions: Codable, Equatable, Sendable {
  private var numbers: [String: Int]

  /// What a note that was never uploaded was made from.
  public static let none = SavedVersions(numbers: [:])

  private init(numbers: [String: Int]) {
    self.numbers = numbers
  }

  /// Of a JSON object of epochs and numbers from 1; it throws for any other.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    numbers = try container.decode([String: Int].self)
    guard numbers.allSatisfy({ epoch, number in Self.isEpoch(epoch) && number >= 1 }) else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription:
          "an epoch is not 1 to 32 characters of a-z and 0-9, or a number is below 1")
    }
  }

  /// Whether `epoch` has the form of a start's of the server: 1 to 32 characters of a-z and 0-9.
  static func isEpoch(_ epoch: String) -> Bool {
    (1...32).contains(epoch.utf8.count)
      && epoch.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(numbers)
  }

  public var isEmpty: Bool { numbers.isEmpty }

  /// Whether whoever made this had seen `other`: for each epoch of `other` this has the same number or a higher one.
  public func covers(_ other: SavedVersions) -> Bool {
    other.numbers.allSatisfy { epoch, number in numbers[epoch, default: 0] >= number }
  }

  /// What one who has seen both was made from: for each epoch the higher number.
  public func joined(with other: SavedVersions) -> SavedVersions {
    SavedVersions(numbers: numbers.merging(other.numbers, uniquingKeysWith: max))
  }

  /// One line of JSON, its keys sorted: what the device's file holds and its log says. Two of them are compared as values,
  /// as the order is the encoder's, but for `{}`, which has one spelling.
  public var json: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    // Strings and integers, which JSON holds
    guard let data = try? encoder.encode(self) else {
      fatalError("the versions \(numbers) did not encode as JSON")
    }
    return String(decoding: data, as: UTF8.self)
  }

  public init(json: String) throws {
    self = try JSONDecoder().decode(Self.self, from: Data(json.utf8))
  }
}

extension KeyedDecodingContainer {
  /// The versions of a note the server has, which every save gives a number: none are those of a note never uploaded, and a
  /// note that stood on them would be uploaded as a new one.
  func decodeOfASave(forKey key: Key) throws -> SavedVersions {
    let versions = try decode(SavedVersions.self, forKey: key)
    guard !versions.isEmpty else {
      throw DecodingError.dataCorruptedError(
        forKey: key, in: self, debugDescription: "a saved note stands on no version")
    }
    return versions
  }

  func decodeEpoch(forKey key: Key) throws -> String {
    let epoch = try decode(String.self, forKey: key)
    guard SavedVersions.isEpoch(epoch) else {
      throw DecodingError.dataCorruptedError(
        forKey: key, in: self, debugDescription: "an epoch is 1 to 32 characters of a-z and 0-9")
    }
    return epoch
  }
}
