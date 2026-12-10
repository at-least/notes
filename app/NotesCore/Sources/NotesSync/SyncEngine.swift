import CryptoKit
import Foundation
import NotesAPI
import os

public actor Sync {
    private let store: LocalStore
    private let api: NotesAPI
    private let masterKey: @Sendable () async throws(KeychainReadFailure) -> SymmetricKey?
    private let locale: Locale
    private let calendar: Calendar
    private var running: Task<SyncStatus, Never>?
    private var needsRerun = false
    private let logger = Logger(subsystem: "com.newlix.notesapp", category: "sync")

    public init(
        store: LocalStore, api: NotesAPI, locale: Locale, calendar: Calendar,
        masterKey: @escaping @Sendable () async throws(KeychainReadFailure) -> SymmetricKey?
    ) {
        self.store = store
        self.api = api
        self.locale = locale
        self.calendar = calendar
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
            let (status, leftDirty) = await run()
            if leftDirty, !pushedAgain {
                pushedAgain = true
                continue
            }
            if !needsRerun { return status }
        }
    }

    /// The status, and whether the sync left a note dirty on the server's version: it goes up in the same sync, once.
    private func run() async -> (SyncStatus, leftDirty: Bool) {
        let started = ContinuousClock.now
        var refusals = Refusals()
        var counts = RunCounts()
        var leftDirty = false
        let end: SyncEnd?
        var failure: (any Error)?
        do {
            let key = try await readMasterKey()
            guard case .present(let keyring) = try await api.keyring() else {
                throw SyncEnd.needsUnlock(.noKeyringOnServer)
            }
            if let stop = SyncDecisions.keyringCheck(blob: keyring.blob, key: key) { throw stop }
            leftDirty = try await push(key: key, timeZone: calendar.timeZone, refusals: &refusals, counts: &counts)
            let pullLeftDirty = try await pull(key: key, counts: &counts)
            leftDirty = leftDirty || pullLeftDirty
            end = nil
        } catch let stop as SyncEnd {
            end = stop
        } catch let error as NotesAPIError {
            failure = error
            end = SyncEnd(error)
        } catch {
            failure = error
            end = .cantSync
        }
        let ended = end.map { String(describing: $0) } ?? "ok"
        let cause = failure.map { " on \(String(describing: $0))" } ?? ""
        let ms = (ContinuousClock.now - started) / .milliseconds(1)
        logger.log(
            "sync ended \(ended, privacy: .public)\(cause, privacy: .public) after \(Int(ms), privacy: .public) ms, \(counts.pushed, privacy: .public) pushed, \(counts.pulled, privacy: .public) pulled"
        )
        return (SyncStatus(end: end, refusals: refusals, locale: locale, calendar: calendar), leftDirty && end == nil)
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

    /// Whether a note the push answered is still dirty.
    private func push(
        key: SymmetricKey, timeZone: TimeZone, refusals: inout Refusals, counts: inout RunCounts
    ) async throws -> Bool {
        var leftDirty = false
        for id in try store.dirtyNoteIDs() {
            guard let note = try store.note(id: id) else { continue }
            let content = try SyncDecisions.wireContent(of: note, key: key)
            do {
                let outcome = try await api.putNote(id: note.id, baseVersion: note.base, content: content)
                let write = try SyncDecisions.pushWrite(
                    local: note, outcome: outcome, key: key,
                    newID: UUID().uuidString.lowercased(), timeZone: timeZone)
                try store.writePushAnswer(write, for: note)
                counts.pushed += 1
                if case .rebaseWithCopy(let base, let copy) = write {
                    logger.log(
                        "note \(note.id, privacy: .public) met server version \(base, privacy: .public): conflict copy \(copy.id, privacy: .public) written"
                    )
                }
                if write.leavesNoteDirty { leftDirty = true }
            } catch let error as NotesAPIError {
                guard let refused = refusals.refusing(error, note: RefusedNote(note)) else { throw error }
                logger.log(
                    "note \(note.id, privacy: .public) refused by the server: \(String(describing: error), privacy: .public)")
                refusals = refused
            }
        }
        return leftDirty
    }

    /// Whether the pull left a note dirty: a rebase on a restored server, or the sweep at a resync's end.
    private func pull(key: SymmetricKey, counts: inout RunCounts) async throws -> Bool {
        var leftDirty = false
        var point = try store.pullPoint()
        var since = point.resume
        while true {
            let page = try await api.changes(since: since)
            let resync: ResyncWrite
            switch SyncDecisions.walkPlan(point: point, since: since, page: page) {
            case .refetchFromZero:
                since = 0
                continue
            case .stalled:
                throw SyncEnd.serverProblem
            case .apply(let write):
                resync = write
            }
            let local = try store.notes(ids: page.notes.map(\.id))
            let writes = try SyncDecisions.pullWrites(local: local, rows: page.notes, key: key)
            let markedDirty = try store.writePullPage(
                writes: writes, resume: page.next, epoch: page.epoch, resync: resync)
            counts.pulled += page.notes.count
            if markedDirty > 0 { leftDirty = true }
            point = PullPoint(resume: page.next, epoch: page.epoch, isResyncing: resync.walkContinues)
            since = page.next
            if !page.hasMore { return leftDirty }
        }
    }
}

private struct RunCounts {
    var pushed = 0
    var pulled = 0
}
