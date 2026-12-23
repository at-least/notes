public import Logging
import Synchronization

/// The server's log lines, kept for the test that reads them.
public final class KeptLines: Sendable {
  private let lines = Mutex<[String]>([])

  public init() {}

  /// The lines logged since this was last asked.
  public func take() -> [String] {
    lines.withLock { lines in
      let taken = lines
      lines = []
      return taken
    }
  }

  fileprivate func keep(_ line: String) {
    lines.withLock { $0.append(line) }
  }

  /// A logger that keeps its lines here, from `level` up.
  public func logger(from level: Logger.Level) -> Logger {
    var logger = Logger(label: "test", factory: { _ in KeptLog(self) })
    logger.logLevel = level
    return logger
  }
}

/// A log handler keeping every line it is given in a `KeptLines`. A value, as swift-log asks of a handler: a logger's
/// level is its own handler's.
private struct KeptLog: LogHandler {
  private let lines: KeptLines
  var logLevel: Logger.Level = .trace

  init(_ lines: KeptLines) {
    self.lines = lines
  }

  func log(event: LogEvent) {
    lines.keep("\(event.message)")
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { nil }
    set {}
  }

  var metadata: Logger.Metadata {
    get { [:] }
    set {}
  }
}
