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
    var pushedAgain = false
    while true {
      needsRerun = false
      let run = await run()
      if run.leavesSomethingWaiting, !pushedAgain {
        pushedAgain = true
        continue
      }
      if !needsRerun { return run.status }
    }
  }

  /// One run, logged by its record.
  func run() async -> SyncRun {
    let started = ContinuousClock.now
    var refusals = Refusals()
    var record = SyncRun()
    let end: SyncEnd?
    do {
      let key = try await readMasterKey()
      guard case .present(let keyring) = try await api.keyring() else {
        throw SyncEnd.needsUnlock(.noKeyringOnServer)
      }
      if let stop = SyncDecisions.keyringCheck(blob: keyring.blob, key: key) { throw stop }
      try await push(key: key, timeZone: calendar.timeZone, refusals: &refusals, record: &record)
      try await pull(key: key, timeZone: calendar.timeZone, record: &record)
      end = nil
    } catch let stop as SyncEnd {
      end = stop
    } catch let error as NotesAPIError {
      record.failure = String(describing: error)
      end = SyncEnd(error)
    } catch {
      record.failure = String(describing: error)
      end = .cantSync
    }
    record.end = end
    record.milliseconds = Int((ContinuousClock.now - started) / .milliseconds(1))
    record.status = SyncStatus(
      end: end, refusals: refusals, now: now(), locale: locale, calendar: calendar)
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
    guard let key else { throw .needsUnlock(.noKeyOnDevice) }
    return key
  }

  private func push(
    key: SymmetricKey, timeZone: TimeZone, refusals: inout Refusals, record: inout SyncRun
  ) async throws {
    for id in try await store.waitingNoteIDs() {
      guard let note = try await store.storedNote(id: id) else { continue }
      let content = try SyncDecisions.wireContent(of: note, key: key)
      var sent = note
      var hash: SentHash?
      if case .live(let blob) = content {
        let blobsHash = SentHash(of: blob)
        // Before the put, as nothing can say afterwards that the server may hold the blob. An app write made since the
        // read leaves the note to the next run
        guard let remembering = try await store.rememberSending(blobsHash, of: note) else {
          continue
        }
        (sent, hash) = (remembering, blobsHash)
      }
      do {
        let outcome = try await api.putNote(
          id: note.id, base: note.base, sameAsBase: note.waiting == .lost, content: content)
        let write = try SyncDecisions.answerWrite(
          sent: sent, outcome: outcome, key: key, timeZone: timeZone,
          newID: { UUID().uuidString.lowercased() })
        let landed = try await store.writePushAnswer(write)
        if landed { record.pushed += 1 }
        if landed { record.note(write) }
      } catch let error as NotesAPIError {
        guard let refused = refusals.refusing(error, note: RefusedNote(note)) else { throw error }
        logger.log(
          "note \(note.id, privacy: .public) refused by the server: \(String(describing: error), privacy: .public)"
        )
        refusals = refused
        // The server took nothing of this put
        if let hash { try await store.forgetSending(hash, of: note.id) }
      }
    }
  }

  private func pull(key: SymmetricKey, timeZone: TimeZone, record: inout SyncRun) async throws {
    var point = try await store.pullPoint()
    var since = point?.resume ?? 0
    while true {
      let page = try await api.changes(since: since)
      let walk: WalkPage?
      switch SyncDecisions.plan(for: page, since: since, point: point) {
      case .refetchFromZero:
        since = 0
        continue
      case .stalled:
        throw SyncEnd.serverProblem
      case .apply(let walkPage):
        walk = walkPage
      }
      let local = try await store.storedNotes(ids: page.notes.map(\.id))
      let writes = try SyncDecisions.pullWrites(
        local: local, rows: page.notes, key: key, timeZone: timeZone,
        newID: { UUID().uuidString.lowercased() })
      let written = try await store.writePullPage(
        writes: writes, resume: page.next, epoch: page.epoch, walk: walk)
      record.pulled += page.notes.count
      for write in written.landed { record.note(write) }
      if written.swept > 0 { record.leavesSomethingWaiting = true }
      point = written.point
      since = page.next
      if !page.hasMore { return }
    }
  }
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
