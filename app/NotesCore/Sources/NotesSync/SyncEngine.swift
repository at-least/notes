import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

/// Push, then pull, one sync at a time.
public actor Sync {
    private let store: LocalStore
    private let api: NotesAPI
    private let masterKey: @Sendable () async throws -> SymmetricKey?
    private var lastStatus: SyncStatus = .idle
    private var isSyncing = false

    public init(
        store: LocalStore, api: NotesAPI,
        masterKey: @escaping @Sendable () async throws -> SymmetricKey?
    ) {
        self.store = store
        self.api = api
        self.masterKey = masterKey
    }

    /// Stops the run: nothing past the unreadable row or row answer is
    /// written, and the resume point never passes it.
    private struct DecryptFailed: Error {}

    /// Safe to call from any trigger: a call while a sync runs returns at
    /// once with that sync's previous status, and only one set of requests
    /// ever goes out.
    @discardableResult
    public func syncNow() async -> SyncStatus {
        if isSyncing {
            return lastStatus
        }
        isSyncing = true
        defer { isSyncing = false }
        lastStatus = await run()
        return lastStatus
    }

    private func run() async -> SyncStatus {
        let key: SymmetricKey
        do {
            guard let unlocked = try await masterKey() else { return .needsUnlock }
            key = unlocked
        } catch {
            return .failed(SyncMessages.couldNotSync)
        }
        do {
            // Stale key: the keyring's key_id tells whether the Keychain key
            // is the current one without decrypting a note. The app deletes
            // the Keychain item on .needsUnlock; local plaintext stays and
            // dirty notes upload after unlock.
            guard case .present(let keyring) = try await api.getKeyring() else { return .needsUnlock }
            let serverKeyID = try? NotesCrypto.keyringKeyID(keyring.blob)
            guard serverKeyID == NotesCrypto.keyID(for: key) else { return .needsUnlock }

            let refused = try await push(key: key)
            try await pull(key: key)
            // The too-large message wins over the rejected one: it tells the
            // user a way out. Each names its own note's title.
            if let title = refused.tooLarge {
                return .failed(SyncMessages.tooLarge(title))
            }
            if let title = refused.rejected {
                return .failed(SyncMessages.rejected(title))
            }
            return .idle
        } catch is DecryptFailed {
            return .failed(SyncMessages.decryptFailed)
        } catch let error as NotesAPIError {
            return Self.status(for: error)
        } catch {
            return .failed(SyncMessages.couldNotSync)
        }
    }

    private static func status(for error: NotesAPIError) -> SyncStatus {
        switch error {
        case .network:
            // Offline is deliberately silent, like a healthy sync.
            return .idle
        case .serverError, .badResponse:
            return .failed(SyncMessages.serverProblem)
        case .badRequest, .tooLarge:
            // These are handled where they are thrown; reaching the boundary
            // means a rule was applied in the wrong place.
            return .failed(SyncMessages.couldNotSync)
        }
    }

    // MARK: push

    /// Uploads everything dirty, oldest edit first.
    ///
    /// Returns the title of the first note refused as too large and of the
    /// first rejected as malformed (nil when none); the sync continues with
    /// the next note. A give-up throws — every unfinished note stays dirty.
    private func push(key: SymmetricKey) async throws -> (tooLarge: String?, rejected: String?) {
        var tooLarge: String?
        var rejected: String?
        for note in try store.dirtyNotes() {
            let content: NoteContent
            if note.deleted {
                content = .deleted
            } else if let stored = note.blob {
                // A locked note uploads its stored blob verbatim; the master
                // key never touches it.
                content = .live(stored)
            } else {
                guard let text = note.text else {
                    fatalError("unlocked dirty note \(note.id) has no text: store bug")
                }
                content = .live(try NotesCrypto.encryptNote(text, id: note.id, key: key))
            }
            do {
                let outcome = try await api.putNote(id: note.id, baseVersion: note.baseVersion, content: content)
                var plan: PushPlan
                switch outcome {
                case .applied:
                    plan = SyncDecisions.pushPlan(note: note, outcome: outcome, server: nil, copyID: "")
                case .conflict:
                    plan = SyncDecisions.pushPlan(
                        note: note, outcome: outcome,
                        server: try serverContent(outcome, key: key),
                        copyID: UUID().uuidString.lowercased())
                }
                guard try store.applyPush(plan, note: note) else {
                    // A raced edit won between the read and the write; the
                    // note's next push resolves it.
                    continue
                }
            } catch let error as NotesAPIError {
                switch error {
                case .tooLarge:
                    tooLarge = tooLarge ?? note.title
                case .badRequest:
                    rejected = rejected ?? note.title
                case .network, .serverError, .badResponse:
                    // Nothing is lost; the next trigger retries.
                    throw error
                }
            }
        }
        return (tooLarge: tooLarge, rejected: rejected)
    }

    /// The conflict row's readable side, prepared before deciding: a locked
    /// row yields its bytes untouched; an ordinary row yields its text, and
    /// text the key cannot read ends the sync with the decrypt message —
    /// rebase would meet the same row forever.
    ///
    /// A deleted row carries no content, and its decision needs none.
    private func serverContent(_ outcome: PutNoteOutcome, key: SymmetricKey) throws -> ServerContent? {
        guard case .conflict(let current) = outcome else { return nil }
        guard let current, !current.deleted else { return nil }
        guard let blob = current.blob else { throw DecryptFailed() }
        if NotesCrypto.isLockedNote(blob) {
            return .locked(blob)
        }
        return .text(try decrypt(blob, id: current.id, key: key))
    }

    // MARK: pull

    private func pull(key: SymmetricKey) async throws {
        var knownEpoch = try store.pullEpoch
        var resume = (try store.pullCursor) ?? 0
        var resyncing = try store.resyncPending
        var more = true
        while more {
            var page = try await api.changes(since: resume)
            var step: ResyncStep
            if page.epoch != knownEpoch {
                // A different epoch means seqs may have gone backwards (the
                // server database was restored): restart the walk from the
                // beginning and remember every id it returns. The flag and
                // the seen ids persist with each page, so a crash mid-walk
                // resumes the same walk instead of silently dropping its
                // sweep. A flip page that is also the walk's last carries the
                // sweep itself.
                resyncing = true
                if resume != 0 {
                    page = try await api.changes(since: 0)
                }
                resume = 0
                knownEpoch = page.epoch
                step =
                    page.more
                    ? .start(ids: page.notes.map(\.id))
                    : .finish(ids: page.notes.map(\.id))
                if case .finish = step { resyncing = false }
            } else if resyncing, !page.more {
                step = .finish(ids: page.notes.map(\.id))
                resyncing = false
            } else if resyncing {
                step = .page(ids: page.notes.map(\.id))
            } else {
                step = .none
            }
            // Decide every row before writing any: each decision sees what
            // the earlier decisions of this page leave, so two rows for one
            // id compose instead of colliding. A row the engine cannot read
            // ends the sync here — nothing of the page is written and the
            // resume point never passes the row; the retry meets it again.
            var fold: [String: Folded] = [:]
            var actions: [PageAction] = []
            for row in page.notes {
                let prior: Folded?
                switch fold[row.id] {
                case .raced:
                    continue
                case .absent:
                    prior = .absent
                case .row(let note):
                    prior = .row(note)
                case nil:
                    prior = Self.folded(try store.note(id: row.id)).map(Folded.row) ?? .absent
                }
                let plan = SyncDecisions.pullPlan(
                    local: prior?.note, rowDeleted: row.deleted, rowVersion: row.version)
                switch plan {
                case .nothing:
                    fold[row.id] = prior
                case .remove:
                    let local = Self.existing(prior, row: row)
                    actions.append(.remove(id: row.id, expectedRevision: local.revision))
                    fold[row.id] = .absent
                case .keepLocal(let version):
                    let local = Self.existing(prior, row: row)
                    actions.append(.keepLocal(id: row.id, expectedRevision: local.revision, version: version))
                    fold[row.id] = .row(FoldedNote(isDirty: true, baseVersion: version, revision: local.revision))
                case .insert(let version):
                    let content = try pulledContent(row, key: key)
                    actions.append(.insert(id: row.id, content: content, version: version, editedAt: row.updatedAt))
                    fold[row.id] = .row(FoldedNote(isDirty: false, baseVersion: version, revision: 1))
                case .replace(let version):
                    let local = Self.existing(prior, row: row)
                    let content = try pulledContent(row, key: key)
                    actions.append(
                        .replace(
                            id: row.id, expectedRevision: local.revision, content: content,
                            version: version, editedAt: row.updatedAt))
                    fold[row.id] = .row(FoldedNote(isDirty: false, baseVersion: version, revision: local.revision))
                }
            }
            try store.applyPage(resume: page.next, epoch: page.epoch, actions: actions, resync: step)
            more = page.more
            resume = page.next
        }
    }

    /// The local row a pull decision sees, or what the earlier decisions of
    /// this page leave in its place.
    private enum Folded {
        case absent
        case row(FoldedNote)
        /// An editor write won the row's compare-and-set: every later
        /// decision for the id is skipped, the note's own push resolves it.
        case raced

        var note: FoldedNote? {
            if case .row(let existing) = self { return existing }
            return nil
        }
    }

    private static func folded(_ note: Note?) -> FoldedNote? {
        note.map { FoldedNote(isDirty: $0.dirty, baseVersion: $0.baseVersion, revision: $0.revision) }
    }

    private static func existing(_ prior: Folded?, row: NoteRow) -> FoldedNote {
        switch prior {
        case .row(let note):
            return note
        default:
            fatalError("pullPlan returned a row plan for note \(row.id) without a local row")
        }
    }

    /// A locked-format row stores verbatim — the master key never touches
    /// it; an ordinary row decrypts into text.
    private func pulledContent(_ row: NoteRow, key: SymmetricKey) throws -> PulledContent {
        if let blob = row.blob, NotesCrypto.isLockedNote(blob) {
            return .lockedBlob(blob)
        }
        return .text(try decrypt(row.blob, id: row.id, key: key))
    }

    private func decrypt(_ blob: Data?, id: String, key: SymmetricKey) throws -> String {
        guard let blob else { throw DecryptFailed() }
        do {
            return try NotesCrypto.decryptNote(blob, id: id, key: key)
        } catch {
            throw DecryptFailed()
        }
    }
}
