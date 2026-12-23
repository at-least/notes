import Foundation

/// What a content was made from (PLAN.md, "Server contract", Versions).
///
/// It has no `<` and is no integer literal, so that versions of two databases do not compile compared as numbers.
public struct SavedVersions: Codable, Equatable, Sendable {
  private var numbers: [String: Int64]

  /// What a note that was never uploaded was made from.
  public static let none = SavedVersions(numbers: [:])

  private init(numbers: [String: Int64]) {
    self.numbers = numbers
  }

  /// Of a JSON object of epochs, none empty, and numbers from 1; it throws for any other.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    numbers = try container.decode([String: Int64].self)
    guard numbers.allSatisfy({ epoch, number in !epoch.isEmpty && number >= 1 }) else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "an epoch is empty or a number is below 1")
    }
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

  /// The number of the next save under `epoch` made from this, over a row whose count is `version`: past both. Nil
  /// where an Int64 holds none.
  func nextNumber(over version: Int64, under epoch: String) -> Int64? {
    let (number, overflow) = max(version, numbers[epoch, default: 0]).addingReportingOverflow(1)
    return overflow ? nil : number
  }

  /// The versions of what is saved from this under `epoch` as `number`.
  func saved(under epoch: String, as number: Int64) -> SavedVersions {
    var saved = self
    saved.numbers[epoch] = number
    return saved
  }

  /// One line of JSON, its keys sorted: what the table holds and a log line shows.
  public var json: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    // Strings and integers, which JSON holds
    guard let data = try? encoder.encode(self) else {
      fatalError("the versions \(numbers) did not encode as JSON")
    }
    return String(decoding: data, as: UTF8.self)
  }
}
