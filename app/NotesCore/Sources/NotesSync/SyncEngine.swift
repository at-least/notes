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

    /// The status, and whether the push left a note dirty on the server's version: it goes up in the same sync, once.
    private func run() async -> (SyncStatus, leftDirty: Bool) {
        var refusals = Refusals()
        var leftDirty = false
        let end: SyncEnd?
        do {
            let key = try await readMasterKey()
            guard case .present(let keyring) = try await api.getKeyring() else { throw SyncEnd.needsUnlock }
            if let stop = SyncDecisions.keyringCheck(blob: keyring.blob, key: key) { throw stop }
            leftDirty = try await push(key: key, timeZone: calendar.timeZone, refusals: &refusals)
            try await pull(key: key)
            end = nil
        } catch let stop as SyncEnd {
            end = stop
        } catch let error as NotesAPIError {
            end = .of(error)
        } catch {
            logger.error("sync ended on a local failure: \(String(describing: error), privacy: .public)")
            end = .cantSync
        }
        return (SyncStatus(end: end, refusals: refusals, locale: locale, calendar: calendar), leftDirty && end == nil)
    }

    private func readMasterKey() async throws(SyncEnd) -> SymmetricKey {
        let key: SymmetricKey?
        do {
            key = try await masterKey()
        } catch {
            throw .keychainUnreadable
        }
        guard let key else { throw .needsUnlock }
        return key
    }

    /// Whether a note the push answered is still dirty.
    private func push(key: SymmetricKey, timeZone: TimeZone, refusals: inout Refusals) async throws -> Bool {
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
                if write.leavesTheNoteDirty { leftDirty = true }
            } catch let error as NotesAPIError {
                guard let refused = refusals.refusing(error, title: note.title) else { throw error }
                refusals = refused
            }
        }
        return leftDirty
    }

    private func pull(key: SymmetricKey) async throws {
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
            try store.writePullPage(writes: writes, resume: page.next, epoch: page.epoch, resync: resync)
            point = PullPoint(resume: page.next, epoch: page.epoch, pending: resync.walkContinues)
            since = page.next
            if !page.more { return }
        }
    }
}
