import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import os

/// Push, then pull, one sync at a time.
public actor Sync {
    private let store: LocalStore
    private let api: NotesAPI
    /// The device's master key: nil when the Keychain holds none; throws
    /// `KeychainReadFailure.keychainUnreadable` when the item cannot be read.
    private let masterKey: @Sendable () async throws -> SymmetricKey?
    private var running = false
    /// Set by every caller that arrives during a run: one more sync runs for
    /// all of them, so an edit made during a sync is pushed when it ends, not
    /// at the next launch, activation or edit (user 2026-12-02, T1).
    private var rerun = false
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

    /// A call while a sync runs waits for it.
    ///
    /// One more sync then runs for every caller that arrived meanwhile, and
    /// each gets its status — every caller's status is of a sync that started
    /// after it called. With no second caller, no second run.
    @discardableResult
    public func syncNow() async -> SyncStatus {
        if running {
            rerun = true
            return await withCheckedContinuation { waiting.append($0) }
        }
        running = true
        defer { running = false }
        let status = await runUntilNoWaiter()
        let waiters = waiting
        waiting = []
        for waiter in waiters { waiter.resume(returning: status) }
        return status
    }

    private func runUntilNoWaiter() async -> SyncStatus {
        var status: SyncStatus
        repeat {
            rerun = false
            status = await run()
        } while rerun
        return status
    }

    private func run() async -> SyncStatus {
        // The device's zone and locale at the sync: the two dated messages
        // are the device's (PLAN: device-local time to the minute).
        let locale = Locale.current
        let timeZone = TimeZone.current
        let key: SymmetricKey
        do {
            guard let unlocked = try await masterKey() else { return .needsUnlock }
            key = unlocked
        } catch KeychainReadFailure.keychainUnreadable {
            return .failed(SyncMessages.keychainUnreadable)
        } catch {
            return .retrying(SyncMessages.couldNotSync)
        }
        var refusals = Refusals()
        do {
            // Stale key: the keyring's key_id tells whether the Keychain key
            // is the current one without decrypting a note. The app deletes
            // the Keychain item on .needsUnlock alone (a keyring that does
            // not parse stops the sync with its own message and keeps it,
            // user 2026-12-02); local plaintext stays and dirty notes upload
            // after unlock.
            guard case .present(let keyring) = try await api.getKeyring() else { return .needsUnlock }
            if let end = SyncDecisions.keyringCheck(blob: keyring.blob, key: key) {
                return SyncStatus(end: end, refusals: refusals, locale: locale, timeZone: timeZone)
            }
            try await push(key: key, timeZone: timeZone, refusals: &refusals)
            try await pull(key: key)
            return SyncStatus(end: nil, refusals: refusals, locale: locale, timeZone: timeZone)
        } catch let end as SyncEnd {
            return SyncStatus(end: end, refusals: refusals, locale: locale, timeZone: timeZone)
        } catch let error as NotesAPIError {
            // The keyring read or a changes page failed; the push handles
            // its own answers per note.
            return SyncStatus(end: .of(error), refusals: refusals, locale: locale, timeZone: timeZone)
        } catch {
            // A store write or an encryption failed: the status says the
            // sync will try again, the log says why.
            logger.error("sync ended on a local failure: \(String(describing: error), privacy: .public)")
            return SyncStatus(end: .cantSync, refusals: refusals, locale: locale, timeZone: timeZone)
        }
    }

    // MARK: push

    /// Uploads everything dirty, oldest edit first.
    ///
    /// Each row is read again right before its own request: a note edited
    /// while earlier notes uploaded goes up with its latest text and guard,
    /// instead of as the snapshot's text that the guard then refuses and the
    /// next sync turns into a conflict copy of the device's own earlier text
    /// (user 2026-12-02, T2).
    ///
    /// The title of the first note refused as too large and of the first
    /// rejected as malformed (nil when none) join `refusals` as they come, so
    /// a give-up after them still reports them; the sync continues with the
    /// next note. A give-up throws — every unfinished note stays dirty.
    private func push(key: SymmetricKey, timeZone: TimeZone, refusals: inout Refusals) async throws {
        for id in try store.dirtyNoteIDs() {
            // A note deleted meanwhile at base 0 is gone: nothing to send.
            guard let note = try store.note(id: id) else { continue }
            let content: NoteContent
            if note.deleted {
                content = .deleted
            } else if let stored = note.blob {
                // A locked note uploads its stored blob verbatim; the master
                // key never touches it.
                content = .live(stored)
            } else {
                guard let text = note.text else { throw SyncEnd.cantSync }
                content = .live(try NotesCrypto.encryptNote(text, id: note.id, key: key))
            }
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
                    // Nothing is lost; the next trigger retries.
                    throw error
                }
            }
        }
    }

    // MARK: pull

    private func pull(key: SymmetricKey) async throws {
        var point = try store.pullPoint()
        var since = point.resume
        while true {
            let page = try await api.changes(since: since)
            let resync: ResyncWrite
            switch SyncDecisions.walkWrite(point: point, since: since, page: page) {
            case .refetchFromZero:
                since = 0
                continue
            case .apply(let write):
                resync = write
            }
            // The walk cannot advance on such a page, and without this line
            // it would ask the server forever (user 2026-12-02, T8).
            if page.more && page.next == since { throw SyncEnd.serverProblem }
            let local = try store.notes(ids: page.notes.map(\.id))
            let writes = try SyncDecisions.pullPage(local: local, rows: page.notes, key: key)
            try store.writePullPage(writes: writes, resume: page.next, epoch: page.epoch, resync: resync)
            point = PullPoint(resume: page.next, epoch: page.epoch, pending: resync.walkContinues)
            since = page.next
            if !page.more { return }
        }
    }
}
