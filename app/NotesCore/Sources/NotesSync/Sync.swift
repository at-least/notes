import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

public enum SyncStatus: Equatable, Sendable {
    case idle
    case syncing
    case synced
    /// N dirty notes are waiting.
    case waiting(Int)
    /// The last request failed on the network.
    case offline
    /// The server's key_id differs from the Keychain key.
    case needsUnlock
    /// A note could not sync or could not be decrypted.
    case failed(String)
}

/// Push, then pull, one sync at a time (PLAN.md, Client store and sync).
public actor Sync {
    /// Returns the master key from the Keychain, or nil before first unlock.
    /// Sync reads it on every run so a changed key_id stops the run.
    public typealias MasterKeyProvider = @Sendable () async throws -> SymmetricKey?

    private let store: LocalStore
    private let api: NotesAPI
    private let masterKey: MasterKeyProvider
    private var lastStatus: SyncStatus = .idle
    private var isSyncing = false

    /// Ends the whole sync; the case picks the shown message.
    private enum Stop: Error {
        case decryptFailed
    }

    public init(store: LocalStore, api: NotesAPI, masterKey: @escaping MasterKeyProvider) {
        self.store = store
        self.api = api
        self.masterKey = masterKey
    }

    public func status() async -> SyncStatus {
        lastStatus
    }

    /// Runs push, then pull, and updates the status. Safe to call from any
    /// trigger; concurrent calls collapse into the running one.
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
            return .failed("Sync failed.")
        }
        do {
            // Stale key (PLAN.md): the keyring's key_id tells whether the
            // Keychain key is the current one without decrypting a note. The
            // Keychain item itself is deleted by the app on .needsUnlock;
            // local plaintext stays and dirty notes upload after unlock.
            guard let keyring = try await api.getKeyring() else { return .needsUnlock }
            let serverKeyID = try? NotesCrypto.keyringKeyID(keyring.blob)
            guard serverKeyID == NotesCrypto.keyID(for: key) else { return .needsUnlock }

            let failedNotes = try await push(key: key)
            try await pull(key: key)
            let waiting = try store.dirtyNotes()
            if failedNotes > 0 {
                return .failed("A note could not sync.")
            }
            return waiting.isEmpty ? .synced : .waiting(waiting.count)
        } catch Stop.decryptFailed {
            return .failed("A note could not be decrypted.")
        } catch let error as NotesAPIError {
            return Self.status(for: error)
        } catch {
            return .failed("Sync failed.")
        }
    }

    private static func status(for error: NotesAPIError) -> SyncStatus {
        switch error {
        case .network:
            return .offline
        case .serverError, .badResponse:
            return .failed("The server could not sync.")
        case .badRequest, .tooLarge, .conflict, .conflictKeyring:
            // These are handled where they are thrown; reaching the boundary
            // means a rule was applied in the wrong place.
            return .failed("Sync failed.")
        }
    }

    // MARK: push

    /// Returns how many notes failed with 400 or 413 (marked failed in
    /// memory; the sync continues with the next note).
    private func push(key: SymmetricKey) async throws -> Int {
        var failedNotes = 0
        for note in try store.dirtyNotes() {
            let blob = note.deleted ? nil : try NotesCrypto.encryptNote(note.text, id: note.id, key: key)
            do {
                let response = try await api.putNote(id: note.id, baseVersion: note.baseVersion, deleted: note.deleted, blob: blob)
                try store.pushAccepted(id: note.id, rememberedRev: note.localRev, version: response.version)
            } catch let error as NotesAPIError {
                switch error {
                case .conflict(let current):
                    try resolvePushConflict(note: note, current: current, key: key)
                case .badRequest, .tooLarge:
                    failedNotes += 1
                case .network, .serverError, .badResponse, .conflictKeyring:
                    // Network error or 5xx ends the sync; nothing is lost, the
                    // next trigger retries.
                    throw error
                }
            }
        }
        return failedNotes
    }

    private func resolvePushConflict(note: Note, current: NoteRow?, key: SymmetricKey) throws {
        guard let current else {
            // base_version > 0 and the note is gone: the server database was
            // restored. Rebase on nothing; the note goes up again as a create.
            try store.pushStaleBase(id: note.id, rememberedRev: note.localRev, baseVersion: 0)
            return
        }
        if current.version < note.baseVersion {
            try store.pushStaleBase(id: note.id, rememberedRev: note.localRev, baseVersion: current.version)
            return
        }
        let currentText: String?
        if current.deleted {
            currentText = nil
        } else {
            guard let blob = current.blob else { throw Stop.decryptFailed }
            do {
                currentText = try NotesCrypto.decryptNote(blob, id: current.id, key: key)
            } catch {
                throw Stop.decryptFailed
            }
        }
        // Lost 200: the server already holds exactly what was sent, so the
        // earlier attempt was accepted and only its response went missing.
        if let currentText, currentText == note.text {
            try store.pushAccepted(id: note.id, rememberedRev: note.localRev, version: current.version)
            return
        }
        switch (note.deleted, current.deleted) {
        case (false, false):
            // edited | edited: the original note keeps the local text; the
            // server text goes into a conflict copy (a new note, base 0).
            try store.pushStaleBase(id: note.id, rememberedRev: note.localRev, baseVersion: current.version)
            try store.insertConflictCopy(
                id: UUID().uuidString.lowercased(),
                text: Self.conflictCopyText(serverText: currentText!, updatedAt: current.updatedAt),
                updatedAt: current.updatedAt
            )
        case (false, true):
            // edited | deleted: local text wins; the next push undeletes.
            try store.pushStaleBase(id: note.id, rememberedRev: note.localRev, baseVersion: current.version)
        case (true, false):
            // deleted | edited: server text wins, clean.
            try store.pullTakeServerText(
                id: note.id, rememberedRev: note.localRev,
                text: currentText!, version: current.version, updatedAt: current.updatedAt
            )
        case (true, true):
            // deleted | deleted: remove the local row.
            try store.pullRemove(id: note.id, rememberedRev: note.localRev)
        }
    }

    private static func conflictCopyText(serverText: String, updatedAt: Int) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let date = Date(timeIntervalSince1970: Double(updatedAt) / 1000)
        return "Conflict copy, \(formatter.string(from: date))\n\n\(serverText)"
    }

    // MARK: pull

    private func pull(key: SymmetricKey) async throws {
        var knownEpoch = try store.syncValue(forKey: "epoch")
        var since = (try store.syncValue(forKey: "cursor")).flatMap(Int.init) ?? 0
        var seenIDs = Set<String>()
        var fullResync = false
        var more = true
        while more {
            var page = try await api.changes(since: since, limit: 500)
            if page.epoch != knownEpoch {
                // A different epoch means seqs may have gone backwards (the
                // server database was restored): restart from cursor 0 and
                // remember every id the pull returns.
                fullResync = true
                seenIDs = []
                if since != 0 {
                    page = try await api.changes(since: 0, limit: 500)
                }
                since = 0
                knownEpoch = page.epoch
            }
            try store.transaction {
                for row in page.notes {
                    seenIDs.insert(row.id)
                    let local = try store.note(id: row.id)
                    if let local {
                        // Dirty notes are skipped; their push resolves them.
                        if local.isDirty { continue }
                        if row.version < local.baseVersion {
                            try store.pullMarkLocalNewer(id: row.id, rememberedRev: local.localRev, version: row.version)
                            continue
                        }
                        if row.deleted {
                            try store.pullRemove(id: row.id, rememberedRev: local.localRev)
                            continue
                        }
                        try store.pullOverwrite(
                            id: row.id, rememberedRev: local.localRev,
                            text: try decrypt(row.blob, id: row.id, key: key),
                            version: row.version, updatedAt: row.updatedAt
                        )
                    } else {
                        guard !row.deleted else { continue }
                        try store.pullInsert(
                            id: row.id,
                            text: try decrypt(row.blob, id: row.id, key: key),
                            version: row.version, updatedAt: row.updatedAt
                        )
                    }
                }
                // cursor and epoch commit together with the page's rows.
                try store.setSyncValue(forKey: "cursor", value: String(page.next))
                try store.setSyncValue(forKey: "epoch", value: page.epoch)
            }
            more = page.more
            since = page.next
        }
        if fullResync {
            // Clean uploaded notes the pull never returned were lost in the
            // restore: re-create them on the next push.
            for note in try store.cleanSyncedNotes() where !seenIDs.contains(note.id) {
                try store.recreateAfterRestore(id: note.id, rememberedRev: note.localRev)
            }
        }
    }

    private func decrypt(_ blob: Data?, id: String, key: SymmetricKey) throws -> String {
        guard let blob else { throw Stop.decryptFailed }
        do {
            return try NotesCrypto.decryptNote(blob, id: id, key: key)
        } catch {
            throw Stop.decryptFailed
        }
    }
}
