import os

/// The one way a line comes into the app's log, which is public there as it is written (PLAN.md, Records).
public struct Log: Sendable {
  public enum Category: String, Sendable {
    case keychain, session, store, sync
  }

  private let logger: Logger

  public init(_ category: Category) {
    logger = Logger(subsystem: "com.newlix.notesapp", category: category.rawValue)
  }

  public func error(_ line: LogLine) {
    for part in line.parts { logger.error("\(part, privacy: .public)") }
  }
  /// The system's level `default`, as `Logger.log` gives it.
  public func log(_ line: LogLine) {
    for part in line.parts { logger.log("\(part, privacy: .public)") }
  }
  public func info(_ line: LogLine) {
    for part in line.parts { logger.info("\(part, privacy: .public)") }
  }
}

extension LogLine {
  /// The system keeps some 1,015 bytes of a line's words and writes `<…>` for the rest (measured 2026-12-26, macOS 27.3): the
  /// words of a store that does not open are longer, and end in the steps that save its rows.
  static let mostBytesOfAPart = 900

  /// The line as the system's log takes it whole: itself, or, where it is too long for that, its parts in their order, each cut
  /// behind a space where it has one and with its number at its end.
  var parts: [String] {
    var parts: [String] = []
    var rest = text.unicodeScalars[...]
    repeat {
      var bytes = 0
      let most = rest.prefix { scalar in
        bytes += UTF8.width(scalar)
        return bytes <= Self.mostBytesOfAPart
      }
      let space = most.endIndex == rest.endIndex ? nil : most.lastIndex(of: " ")
      let part = space.map { rest[...$0] } ?? most
      parts.append(String(part))
      rest = rest[part.endIndex...]
    } while !rest.isEmpty
    guard parts.count > 1 else { return parts }
    return parts.enumerated().map { "\($1) (part \($0 + 1) of \(parts.count) of this line)" }
  }
}

/// Ends the program with `why`, which the system keeps in its report of the crash: the one way that code of the app stops
/// itself.
public func stopTheProgram(
  _ why: LogLine, file: StaticString = #fileID, line: UInt = #line
) -> Never {
  fatalError(why.text, file: file, line: line)
}
