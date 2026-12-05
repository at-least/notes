import CryptoKit
import Foundation
import NotesAPI
import os

public actor Sync {
    private let store: LocalStore
    private let api: NotesAPI
    private let masterKey: @Sendable () async throws -> SymmetricKey?
    private var isRunning = false
    private var needsRerun = false
    private var waiting: [CheckedContinuation<SyncStatus, Never>] = []
    private let logger = Logger(subsystem: "com.newlix.notesapp", category: "sync")

    public init(
        store: LocalStore, api: NotesAPI,
        masterKey: @escaping @Sendable () async throws -> SymmetricKey?
    ) {
        self.store = store
        self.api = api
        self.masterKey = masterKey
    }

    @discardableResult
    public func syncNow() async -> SyncStatus {
        if isRunning {
            needsRerun = true
            return await withCheckedContinuation { waiting.append($0) }
        }
        isRunning = true
        defer { isRunning = false }
        let status = await runUntilNoWaiter()
        let waiters = waiting
        waiting = []
        for waiter in waiters { waiter.resume(returning: status) }
        return status
    }

    private func runUntilNoWaiter() async -> SyncStatus {
        var status: SyncStatus
        repeat {
            needsRerun = false
            status = await run()
        } while needsRerun
        return status
    }

    private func run() async -> SyncStatus {
        let locale = Locale.current
        let timeZone = TimeZone.current
        var calendar = Calendar.current
        calendar.timeZone = timeZone
        var refusals = Refusals()
        let end: SyncEnd?
        do {
            let key = try await readMasterKey()
            guard case .present(let keyring) = try await api.getKeyring() else { throw SyncEnd.needsUnlock }
            if let stop = SyncDecisions.keyringCheck(blob: keyring.blob, key: key) { throw stop }
            try await push(key: key, timeZone: timeZone, refusals: &refusals)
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
        return SyncStatus(end: end, refusals: refusals, locale: locale, calendar: calendar)
    }

    private func readMasterKey() async throws(SyncEnd) -> SymmetricKey {
        let key: SymmetricKey?
        do {
            key = try await masterKey()
        } catch {
            let end = SyncEnd.of(keyReadFailure: error)
            if end == .cantSync {
                logger.error("sync ended on a master key read: \(String(describing: error), privacy: .public)")
            }
            throw end
        }
        guard let key else { throw .needsUnlock }
        return key
    }

    /// Each row is read right before its own request: sent from one snapshot, a note edited meanwhile comes back as a
    /// conflict copy of the device's own earlier text.
    private func push(key: SymmetricKey, timeZone: TimeZone, refusals: inout Refusals) async throws {
        for id in try store.dirtyNoteIDs() {
            guard let note = try store.note(id: id) else { continue }
            let content = try SyncDecisions.wireContent(of: note, key: key)
            do {
                let outcome = try await api.putNote(id: note.id, baseVersion: note.base, content: content)
                let write = try SyncDecisions.pushWrite(
                    local: note, outcome: outcome, key: key,
                    newID: UUID().uuidString.lowercased(), timeZone: timeZone)
                try store.writePushAnswer(write, for: note)
            } catch let error as NotesAPIError {
                switch error {
                case .tooLarge:
                    refusals.tooLarge = refusals.tooLarge ?? note.title
                case .badRequest:
                    refusals.rejected = refusals.rejected ?? note.title
                case .network, .serverError, .badResponse:
                    throw error
                }
            }
        }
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
