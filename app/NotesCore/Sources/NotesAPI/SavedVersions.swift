import Foundation
import NotesLog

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

  /// Of a JSON object of epochs and numbers from 1; for any other it throws, naming the epoch or the number at fault.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Epoch.self)
    let place = decoder.codingPath.last.map {
      WireForm.name(of: $0, at: Array(decoder.codingPath.dropLast()))
    }
    var numbers: [String: Int] = [:]
    for key in container.allKeys {
      let epoch = try WireForm.epoch(key.stringValue, in: "\(place ?? "versions"), a name in it,")
      let field = "\(place ?? "versions").\(epoch)"
      let wanted = "a whole number from 1"
      guard let number = try? container.decode(Int.self, forKey: key) else {
        throw RefusedAnswer.field(field, found: "no whole number", wanted: wanted)
      }
      guard number >= 1 else {
        throw RefusedAnswer.field(field, found: String(number), wanted: wanted)
      }
      numbers[epoch] = number
    }
    self.numbers = numbers
  }

  private struct Epoch: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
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
    do {
      return String(decoding: try encoder.encode(self), as: UTF8.self)
    } catch {
      stopTheProgram("versions of \(numbers.count) epochs did not encode as JSON: \(error)")
    }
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
    try WireForm.epoch(
      decode(String.self, forKey: key), in: WireForm.name(of: key, at: codingPath))
  }
}
