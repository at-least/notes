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

  /// Of a JSON object of epochs, each 1 to 32 characters of a-z and 0-9, and numbers from 1; it throws for any other.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    numbers = try container.decode([String: Int64].self)
    guard numbers.allSatisfy({ epoch, number in Self.isEpoch(epoch) && number >= 1 }) else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription:
          "an epoch is not 1 to 32 characters of a-z and 0-9, or a number is below 1")
    }
  }

  private static func isEpoch(_ epoch: String) -> Bool {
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
    epochsBehind(other).isEmpty
  }

  /// The epochs of `other` that keep this from covering it, sorted, with this's number (nil where it has none) and
  /// `other`'s.
  public func epochsBehind(_ other: SavedVersions) -> [(epoch: String, own: Int64?, other: Int64)] {
    other.numbers.filter { epoch, number in numbers[epoch, default: 0] < number }
      .sorted { $0.key < $1.key }
      .map { (epoch: $0.key, own: numbers[$0.key], other: $0.value) }
  }

  /// The number of the next save under `epoch` made from this, over a row whose last save had the number `saveNumber`:
  /// past both. Nil where an Int64 holds none.
  func nextNumber(over saveNumber: Int64, under epoch: String) -> Int64? {
    let (number, overflow) = max(saveNumber, numbers[epoch, default: 0]).addingReportingOverflow(1)
    return overflow ? nil : number
  }

  func saved(under epoch: String, as number: Int64) -> SavedVersions {
    var saved = self
    saved.numbers[epoch] = number
    return saved
  }

  /// One line of JSON, its keys sorted: what the table holds.
  public var json: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    // Strings and integers, which JSON holds
    guard let data = try? encoder.encode(self) else {
      fatalError("the versions \(numbers) did not encode as JSON")
    }
    return String(decoding: data, as: UTF8.self)
  }
}
