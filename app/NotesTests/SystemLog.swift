import Foundation
import OSLog
import Testing

@testable import Notes_iOS

/// What the app wrote into one category of the system's log since this was made, by every test that ran meanwhile: a
/// test makes it before what it asks about, and looks for lines that name a note or a key of its own.
///
/// Its start is a line of its own in the log, not a time: the system dates its lines by another clock than `Date.now`,
/// and the two drift apart until the system sets them again. As measured (macOS 27.3, 2026-12-25) a line was dated 0.2 ms
/// late at one time and 10 ms early at another: one written as a test took the time could be dated before that time.
///
/// The system hands a line over later than the app wrote it, on a busy machine by seconds, so a read says nothing of a
/// line that it does not hold. Each function here waits for a line: the one that the test looks for, or one of its own,
/// written once all that the test asks about has happened.
struct SystemLog: Sendable {
  private static let subsystem = "com.newlix.notesapp"

  private let read: @Sendable () async throws -> [String]
  private let write: @Sendable (String) -> Void
  private let start = "the start of what a test looks through: \(UUID().uuidString)"

  init(of category: String) {
    // Before the start's line by far more than the two clocks differ: what is read too much stands before that line
    let before = Date.now.addingTimeInterval(-10)
    self.init(
      read: { try await Self.lines(of: category, since: before) },
      write: { line in
        Logger(subsystem: Self.subsystem, category: category).error("\(line, privacy: .public)")
      })
  }

  /// One that a test hands the lines of.
  init(
    read: @escaping @Sendable () async throws -> [String],
    write: @escaping @Sendable (String) -> Void
  ) {
    (self.read, self.write) = (read, write)
    write(start)
  }

  /// Every line since the start once one that `isLookedFor` is among them, and what was written before this call.
  @MainActor
  func lines(
    with what: String, within bound: Duration = longestWait,
    where isLookedFor: (String) -> Bool
  ) async throws -> [String] {
    let end = "the end of what a test looks through: \(UUID().uuidString)"
    write(end)
    var lines: [String] = []
    do {
      try await waitUntil("\(what) in the log", within: bound) {
        lines = try await Array(read().drop { $0 != start }.dropFirst())
        return lines.contains(where: isLookedFor) && lines.contains(end)
      }
    } catch let late as DidNot {
      throw DidNot("\(late); the lines that came: \(lines)")
    }
    return lines
  }

  /// Every line written since the start and before this call, for a test that holds that one is not among them.
  @MainActor
  func linesSoFar(within bound: Duration = longestWait) async throws -> [String] {
    try await lines(with: "the end of what was written so far", within: bound) { _ in true }
  }

  /// One entry as the system's log has it: the same three at once are one line, handed over twice.
  struct Entry: Hashable {
    let date: Date
    let thread: UInt64
    let line: String
  }

  /// Each line as often as the app wrote it. A read that comes as the system moves its lines from memory to its files
  /// gives some of them twice (iOS 27.2 simulator, 2026-12-25).
  static func eachOnce(_ entries: [Entry]) -> [String] {
    var seen: Set<Entry> = []
    return entries.filter { seen.insert($0).inserted }.map(\.line)
  }

  /// Off the main actor, which the other tests share.
  @concurrent
  private static func lines(of category: String, since before: Date) async throws -> [String] {
    let log = try OSLogStore(scope: .currentProcessIdentifier)
    let entries = try log.getEntries(
      at: log.position(date: before),
      matching: NSPredicate(format: "subsystem == %@ AND category == %@", subsystem, category))
    return eachOnce(
      entries.compactMap { $0 as? OSLogEntryLog }.map {
        Entry(date: $0.date, thread: $0.threadIdentifier, line: $0.composedMessage)
      })
  }
}

@MainActor
@Suite
struct SystemLogTests {
  /// A log whose reads give one line more each, in the order that the lines are written in, as the system's does on a busy
  /// machine.
  private final class LateLog: Sendable {
    private struct Lines {
      var written: [String]
      var given = 0
    }

    private let lines: OSAllocatedUnfairLock<Lines>

    init(_ written: [String]) {
      lines = OSAllocatedUnfairLock(initialState: Lines(written: written))
    }

    func write(_ line: String) {
      lines.withLock { $0.written.append(line) }
    }

    func log() -> SystemLog {
      SystemLog(
        read: { [lines] in
          lines.withLock { held in
            defer { held.given = min(held.given + 1, held.written.count) }
            return Array(held.written.prefix(held.given))
          }
        },
        write: write)
    }
  }

  @Test
  func aLineThatTheSystemHandsOverLateIsWaitedFor() async throws {
    let late = LateLog(["a line from before"])
    let log = late.log()
    late.write("another line")
    late.write("the line")
    let lines = try await log.lines(with: "the line") { $0 == "the line" }
    #expect(lines.prefix(2) == ["another line", "the line"])
  }

  @Test
  func aLineThatATestHoldsNotToBeThereIsSeenThoughTheSystemHandsItOverLate() async throws {
    let late = LateLog([])
    let log = late.log()
    late.write("another line")
    late.write("a private word")
    #expect(try await log.linesSoFar().contains("a private word"))
    let behindTheOther = LateLog([])
    let second = behindTheOther.log()
    behindTheOther.write("the line")
    behindTheOther.write("a private word")
    let lines = try await second.lines(with: "the line") { $0 == "the line" }
    #expect(lines.contains("a private word"))
  }

  /// The system's own log, whose clock is not `Date.now`'s.
  @Test
  func aLineWrittenInTheMomentThatATestBeginsToLookIsRead() async throws {
    let line = "a line of a test's own: \(UUID().uuidString)"
    let log = SystemLog(of: "tests")
    Logger(subsystem: "com.newlix.notesapp", category: "tests").error("\(line, privacy: .public)")
    #expect(try await log.lines(with: "the line") { $0 == line }.first == line)
  }

  @Test
  func aLineThatTheSystemHandsOverTwiceIsOneAndTwoOfTheSameWordsAreTwo() {
    let first = SystemLog.Entry(date: Date(timeIntervalSince1970: 1), thread: 1, line: "a line")
    let later = SystemLog.Entry(date: Date(timeIntervalSince1970: 2), thread: 1, line: "a line")
    #expect(SystemLog.eachOnce([first, first, later]) == ["a line", "a line"])
  }

  @Test
  func aWaitForALineThatDoesNotComeSaysWhichLinesCame() async throws {
    let written = LateLog([])
    let other = written.log()
    written.write("another line")
    _ = try await other.linesSoFar()
    let said = await #expect(throws: DidNot.self) {
      try await other.lines(with: "the line", within: .zero) { $0 == "the line" }
    }
    // Behind it stands the line that ended the look before
    #expect(
      said?.description.hasPrefix(
        "waited 0.0 seconds for the line in the log, which did not come; the lines that came: [\"another line\", "
      )
        == true, "\(said?.description ?? "nothing said")")
  }
}
