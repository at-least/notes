import Foundation

/// What a content was made from (PLAN.md, "Server contract", Versions).
///
/// It has no `<` and is no integer literal, so that versions of two databases do not compile compared as numbers.
public struct SavedVersions: Codable, Equatable, Sendable {
  private var numbers: [Epoch: Int64]

  /// What a note that was never uploaded was made from.
  public static let none = SavedVersions(numbers: [:])

  private init(numbers: [Epoch: Int64]) {
    self.numbers = numbers
  }

  /// Of a JSON object of epochs and numbers from 1; it throws for any other.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    numbers = try container.decode([Epoch: Int64].self)
    guard numbers.values.allSatisfy({ $0 >= 1 }) else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "a number of a version is below 1")
    }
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
  public func epochsBehind(_ other: SavedVersions) -> [(epoch: Epoch, own: Int64?, other: Int64)] {
    other.numbers.filter { epoch, number in numbers[epoch, default: 0] < number }
      .sorted { $0.key.text < $1.key.text }
      .map { (epoch: $0.key, own: numbers[$0.key], other: $0.value) }
  }

  /// The number of the next save under `epoch` made from this, over a row whose last save had the number `saveNumber`:
  /// past both. Nil where an Int64 holds none.
  func nextNumber(over saveNumber: Int64, under epoch: Epoch) -> Int64? {
    let (number, overflow) = max(saveNumber, numbers[epoch, default: 0]).addingReportingOverflow(1)
    return overflow ? nil : number
  }

  func saved(under epoch: Epoch, as number: Int64) -> SavedVersions {
    var saved = self
    saved.numbers[epoch] = number
    return saved
  }

  /// One line of JSON, its keys sorted: what the table holds.
  public var json: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    // Strings and integers, which JSON holds
    do {
      return String(decoding: try encoder.encode(self), as: UTF8.self)
    } catch {
      fatalError("the versions \(numbers) did not encode as JSON: \(error)")
    }
  }
}
