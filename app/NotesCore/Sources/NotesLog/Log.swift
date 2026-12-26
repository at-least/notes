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

  public func error(_ line: LogLine) { logger.error("\(line.text, privacy: .public)") }
  /// The system's level `default`, as `Logger.log` gives it.
  public func log(_ line: LogLine) { logger.log("\(line.text, privacy: .public)") }
  public func info(_ line: LogLine) { logger.info("\(line.text, privacy: .public)") }
}

/// Ends the program with `why`, which the system keeps in its report of the crash: the one way that code of the app stops
/// itself.
public func stopTheProgram(
  _ why: LogLine, file: StaticString = #fileID, line: UInt = #line
) -> Never {
  fatalError(why.text, file: file, line: line)
}
