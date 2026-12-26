public import CryptoKit
public import Foundation
public import NotesAPI
import os

public actor Sync {
  private let store: LocalStore
  private let api: any NotesAPI
  private let masterKey: @Sendable () async throws(KeychainReadFailure) -> SymmetricKey?
  private let locale: Locale
  private let calendar: Calendar
  private let now: @Sendable () -> Int
  private var running: Task<SyncStatus, Never>?
  private var needsRerun = false
  private let logger = Logger(subsystem: "com.newlix.notesapp", category: "sync")

  public init(
    store: LocalStore, api: any NotesAPI, locale: Locale, calendar: Calendar,
    now: @escaping @Sendable () -> Int,
    masterKey: @escaping @Sendable () async throws(KeychainReadFailure) -> SymmetricKey?
  ) {
    self.store = store
    self.api = api
    self.locale = locale
    self.calendar = calendar
    self.now = now
    self.masterKey = masterKey
  }

  /// Runs a sync, or asks the running one to run once more, and returns the status the run ends with.
  ///
  /// The sync runs in a task of its own: a caller's cancellation (a closed window, a later keystroke) neither stops
  /// it nor takes the answer from the callers waiting on it.
  @discardableResult
  public func syncNow() async -> SyncStatus {
    if let running {
      needsRerun = true
      return await running.value
    }
    let task = Task {
      let status = await runUntilNoRerun()
      running = nil
      return status
    }
    running = task
    return await task.value
  }

  private func runUntilNoRerun() async -> SyncStatus {
    var refusals = Refusals()
    var pushedAgain = false
    var begunAgain = false
    while true {
      needsRerun = false
      let run = await run(after: refusals)
      refusals = run.refusals
      // Once in a row: a server that gives a new epoch with each answer would keep the sync going for ever
      let metAnotherStart = run.end == .serverStartedAgain
      if metAnotherStart, !begunAgain {
        begunAgain = true
        continue
      }
      begunAgain = metAnotherStart
      if run.leavesSomethingWaiting, !pushedAgain {
        pushedAgain = true
        continue
      }
      if !needsRerun { return run.status }
    }
  }

  /// One run, logged by its record.
  ///
  /// It rests on one read of the keyring, and all it sends or writes is of the server's start that answered it.
  ///
  /// `earlier` is what the sync's runs before it were refused: this one may end before it comes to such a note again.
  func run(after earlier: Refusals) async -> SyncRun {
    let started = ContinuousClock.now
    var record = SyncRun()
    record.refusals = earlier
    let end: SyncEnd?
    do {
      let key = try await readMasterKey()
      let read = try await api.keyring()
      guard case .present(let keyring) = read.keyring else {
        throw SyncEnd.serverWithoutTheNotes(.noKeyring)
      }
      if let stop = SyncDecisions.keyringCheck(blob: keyring.blob, key: key) { throw stop }
      try await push(
        key: key, epoch: read.epoch, timeZone: calendar.timeZone, record: &record)
      try await pull(key: key, epoch: read.epoch, timeZone: calendar.timeZone, record: &record)
      end = nil
    } catch let stop as SyncEnd {
      end = stop
    } catch let error as NotesAPIError {
      record.failure = String(describing: error)
      end = SyncEnd(error)
    } catch let answer as RuledOutAnswer {
      record.failure = String(describing: answer)
      end = .serverProblem
    } catch {
      record.failure = String(describing: error)
      end = .cantSync
    }
    record.end = end
    record.milliseconds = Int((ContinuousClock.now - started) / .milliseconds(1))
    record.status = SyncStatus(
      end: end, refusals: record.refusals, now: now(), locale: locale, calendar: calendar)
    if end != nil { record.leavesSomethingWaiting = false }
    for line in record.lines {
      logger.log("\(line, privacy: .public)")
    }
    // Whatever ended the run: a page it wrote before may have put a lock over a text, and the call after a lock may
    // have failed
    await store.clearRemovedTexts()
    return record
  }

  private func readMasterKey() async throws(SyncEnd) -> SymmetricKey {
    let key: SymmetricKey?
    do {
      key = try await masterKey()
    } catch {
      throw .keychainUnreadable
    }
    guard let key else { throw .noKeyOnDevice }
    return key
  }

  private func push(
    key: SymmetricKey, epoch: String, timeZone: TimeZone, record: inout SyncRun
  ) async throws {
    let waiting = try await store.waitingNoteIDs()
    record.refusals.keep(only: waiting)
    for id in waiting {
      // The hash is in the store before the put, as nothing can say afterwards that the server may hold the blob
      let read = try await store.recordSending(of: id) { note in
        try SyncDecisions.wireContent(of: note, key: key)
      }
      guard let (note, content, hash) = read else {
        // Gone since the ids were read: nothing of it is there for a sentence to name
        record.refusals.forget(id)
        continue
      }
      do {
        let outcome = try await api.putNote(
          id: note.id, base: note.base, sameAsBase: note.waiting == .lost, content: content,
          epoch: epoch)
        if outcome != .otherEpoch { record.refusals.forget(note.id) }
        let write = try SyncDecisions.answerWrite(
          sent: note, outcome: outcome, key: key, timeZone: timeZone,
          newID: { UUID().uuidString.lowercased() })
        let landed = try await store.writePushAnswer(write)
        if landed { record.pushed += 1 }
        if landed { record.note(write) }
      } catch let error as NotesAPIError {
        guard
          let refused = record.refusals.refusing(
            error, Refusals.Refused(note))
        else { throw error }
        logger.log(
          "note \(note.id, privacy: .public) refused by the server: \(String(describing: error), privacy: .public)"
        )
        record.refusals = refused
        // The server took nothing of this put
        if let hash { try await store.forgetSending(hash, of: note.id) }
      }
    }
  }

  private func pull(
    key: SymmetricKey, epoch: String, timeZone: TimeZone, record: inout SyncRun
  ) async throws {
    var point = try await store.pullPoint()
    let first = SyncDecisions.firstSince(epoch: epoch, point: point)
    var since = first
    for _ in 0..<Self.mostPagesOfARun {
      let page = try await api.changes(since: since)
      guard page.epoch == epoch else { throw SyncEnd.serverStartedAgain }
      let walk: WalkPage?
      switch SyncDecisions.plan(for: page, since: since, point: point) {
      case .doesNotGoOn:
        throw RuledOutAnswer.pageThatDoesNotGoOn(
          rows: page.notes.count, since: since, next: page.next, hasMore: page.hasMore)
      case .apply(let walkPage):
        walk = walkPage
      }
      let written = try await store.writePullPage(
        naming: page.notes.map(\.id), resume: page.next, epoch: page.epoch, walk: walk
      ) { local in
        try SyncDecisions.pullWrites(
          local: local, rows: page.notes, key: key, timeZone: timeZone,
          newID: { UUID().uuidString.lowercased() })
      }
      record.pulled += page.notes.count
      for write in written.writes { record.note(write) }
      if written.swept > 0 { record.leavesSomethingWaiting = true }
      point = written.point
      since = page.next
      if !page.hasMore { return }
    }
    throw RuledOutAnswer.pullWithoutAnEnd(pages: Self.mostPagesOfARun, since: first, next: since)
  }

  /// A page ends at 500 rows or at 1 MiB, so any two that follow each other have 500 rows or 1 MiB between them, and so many
  /// hold 250,000 notes, or 500 MiB, or a part of each: far more than an account does. A pull past them is a server that
  /// says "more" for ever, and an account that has as much all the same is pulled by the syncs after, each from where the
  /// one before it stopped.
  static let mostPagesOfARun = 1000
}

/// What one run did, which its log lines say.
struct SyncRun {
  var status = SyncStatus.idle
  var end: SyncEnd?
  /// The error behind `end`, when one was thrown other than a sync end.
  var failure: String?
  var milliseconds = 0
  /// Answers the run wrote: an answer an app write beat is not counted.
  var pushed = 0
  var pulled = 0
  var copies: [WrittenCopy] = []
  /// What the server refused, in this run and in those of the sync before it.
  var refusals = Refusals()
  /// A note the run left waiting on the server's version: it goes up in the same sync, once. False when the run
  /// ended early.
  var leavesSomethingWaiting = false

  /// Takes in a write that landed, a push's or a pull's.
  mutating func note(_ write: NoteWrite) {
    if write.leavesSomethingWaiting { leavesSomethingWaiting = true }
    if case .change(let read, _, let copy?) = write {
      copies.append(WrittenCopy(noteID: read.id, met: copy.met, copyID: copy.id))
    }
  }

  var lines: [String] {
    let copyLines = copies.map {
      "note \($0.noteID) met server versions \($0.met.json): conflict copy \($0.copyID) written"
    }
    let ended = end.map { String(describing: $0) } ?? "ok"
    let cause = failure.map { " on \($0)" } ?? ""
    return copyLines + [
      "sync ended \(ended)\(cause) after \(milliseconds) ms, \(pushed) pushed, \(pulled) pulled"
    ]
  }
}

struct WrittenCopy: Equatable {
  let noteID: String
  let met: SavedVersions
  let copyID: String
}
