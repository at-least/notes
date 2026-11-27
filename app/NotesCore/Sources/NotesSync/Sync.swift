import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

public enum SyncStatus: Equatable, Sendable {
    case idle
    case synced
    case waiting(Int)
    case offline
    /// The server's key_id differs from the Keychain key.
    case needsUnlock
    case failed(String)
}

/// Push, then pull, one sync at a time.
public actor Sync {
    private let store: LocalStore
    private let api: NotesAPI
    private let masterKey: @Sendable () async throws -> SymmetricKey?
    private var lastStatus: SyncStatus = .idle
    private var isSyncing = false

    /// Ends the whole sync; the case picks the shown message.
    private enum Stop: Error {
        case decryptFailed
    }

    /// - Parameter masterKey: Returns the Keychain master key, or nil before
    ///   first unlock. Read on every run, so a changed key_id stops the run.
    public init(store: LocalStore, api: NotesAPI, masterKey: @escaping @Sendable () async throws -> SymmetricKey?) {
        self.store = store
        self.api = api
        self.masterKey = masterKey
    }

    /// Safe to call from any trigger; concurrent calls collapse into the
    /// running one.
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
            return .failed("Notes couldn't sync.")
        }
        do {
            // Stale key: the keyring's key_id tells whether the Keychain key
            // is the current one without decrypting a note. The app deletes
            // the Keychain item on .needsUnlock; local plaintext stays and
            // dirty notes upload after unlock.
            guard let keyring = try await api.getKeyring() else { return .needsUnlock }
            let serverKeyID = try? NotesCrypto.keyringKeyID(keyring.blob)
            guard serverKeyID == NotesCrypto.keyID(for: key) else { return .needsUnlock }

            let pushed = try await push(key: key)
            try await pull(key: key)
            let waiting = try store.dirtyNotes()
            if pushed.tooLarge {
                // The 413 message wins: it tells the user a way out.
                return .failed("A note is too large to sync. Shorten it or split it.")
            }
            if pushed.failed > 0 {
                return .failed("A note couldn't sync.")
            }
            return waiting.isEmpty ? .synced : .waiting(waiting.count)
        } catch Stop.decryptFailed {
            return .failed("A note couldn't be decrypted.")
        } catch let error as NotesAPIError {
            return Self.status(for: error)
        } catch {
            return .failed("Notes couldn't sync.")
        }
    }

    private static func status(for error: NotesAPIError) -> SyncStatus {
        switch error {
        case .network:
            return .offline
        case .serverError, .badResponse:
            return .failed("Notes couldn't sync. The server had a problem.")
        case .badRequest, .tooLarge, .conflict, .conflictKeyring:
            // These are handled where they are thrown; reaching the boundary
            // means a rule was applied in the wrong place.
            return .failed("Notes couldn't sync.")
        }
    }

    // MARK: push

    /// Returns how many notes failed with 400, and whether any failed with
    /// 413; the sync continues with the next note.
    private func push(key: SymmetricKey) async throws -> (failed: Int, tooLarge: Bool) {
        var failedNotes = 0
        var tooLarge = false
        for note in try store.dirtyNotes() {
            let blob: Data?
            if note.deleted {
                blob = nil
            } else if note.isLocked {
                // A locked note uploads its stored blob verbatim; the master
                // key never touches it.
                blob = note.blob
            } else {
                guard let text = note.text else {
                    fatalError("unlocked dirty note \(note.id) has no text: store bug")
                }
                blob = try NotesCrypto.encryptNote(text, id: note.id, key: key)
            }
            do {
                let version = try await api.putNote(
                    id: note.id, baseVersion: note.baseVersion, deleted: note.deleted, blob: blob)
                try store.pushAccepted(id: note.id, rememberedRev: note.localRev, version: version)
            } catch let error as NotesAPIError {
                switch error {
                case .conflict(let current):
                    try resolvePushConflict(note: note, current: current, key: key)
                case .tooLarge:
                    failedNotes += 1
                    tooLarge = true
                case .badRequest:
                    failedNotes += 1
                case .network, .serverError, .badResponse, .conflictKeyring:
                    // Nothing is lost; the next trigger retries.
                    throw error
                }
            }
        }
        return (failed: failedNotes, tooLarge: tooLarge)
    }

    private func resolvePushConflict(note: Note, current: NoteRow?, key: SymmetricKey) throws {
        guard let current else {
            // The server database was restored: rebase on nothing, the push
            // goes up again as a create.
            try store.pushStaleBase(id: note.id, rememberedRev: note.localRev, baseVersion: 0)
            return
        }
        if current.version < note.baseVersion {
            try store.pushStaleBase(id: note.id, rememberedRev: note.localRev, baseVersion: current.version)
            return
        }
        if current.deleted {
            if note.deleted {
                // deleted | deleted: remove the local row.
                try store.pullRemove(id: note.id, rememberedRev: note.localRev)
            } else {
                // edited | deleted: local text wins; the next push undeletes.
                try store.pushStaleBase(id: note.id, rememberedRev: note.localRev, baseVersion: current.version)
            }
            return
        }
        guard let serverBlob = current.blob else { throw Stop.decryptFailed }
        if note.isLocked || NotesCrypto.blobIsLockedNote(serverBlob) {
            // A locked side holds nothing the master key can read, so the
            // lost-200 text comparison and the conflict copy cannot run. The
            // stored blobs decide: equal blobs mean the earlier upload was
            // accepted and only its response went missing; otherwise the
            // server moved and the note rebases onto current.version and
            // stays dirty — both versions survive in the server's revisions
            // table.
            if note.isLocked, serverBlob == note.blob {
                try store.pushAccepted(id: note.id, rememberedRev: note.localRev, version: current.version)
            } else {
                try store.pushStaleBase(id: note.id, rememberedRev: note.localRev, baseVersion: current.version)
            }
            return
        }
        let currentText = try decrypt(serverBlob, id: current.id, key: key)
        // Lost 200: the server already holds exactly what was sent, so the
        // earlier attempt was accepted and only its response went missing.
        if currentText == note.text {
            try store.pushAccepted(id: note.id, rememberedRev: note.localRev, version: current.version)
            return
        }
        if note.deleted {
            // deleted | edited: server text wins, clean.
            try store.pullTakeServerText(
                id: note.id, rememberedRev: note.localRev,
                text: currentText, version: current.version, updatedAt: current.updatedAt
            )
        } else {
            // edited | edited: the original note keeps the local text; the
            // server text goes into a conflict copy (a new note, base 0).
            try store.pushStaleBase(id: note.id, rememberedRev: note.localRev, baseVersion: current.version)
            try store.insertConflictCopy(
                id: UUID().uuidString.lowercased(),
                text: Self.conflictCopyText(serverText: currentText, updatedAt: current.updatedAt),
                updatedAt: current.updatedAt
            )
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
            var page = try await api.changes(since: since)
            if page.epoch != knownEpoch {
                // A different epoch means seqs may have gone backwards (the
                // server database was restored): restart from cursor 0 and
                // remember every id the pull returns.
                fullResync = true
                seenIDs = []
                if since != 0 {
                    page = try await api.changes(since: 0)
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
                        if let rowBlob = row.blob, NotesCrypto.blobIsLockedNote(rowBlob) {
                            // A locked row stores verbatim, without the
                            // master key; it also replaces a locally locked
                            // clean note with the server's newer blob.
                            try store.pullOverwriteLocked(
                                id: row.id, rememberedRev: local.localRev,
                                blob: rowBlob, version: row.version, updatedAt: row.updatedAt
                            )
                        } else {
                            // A format-0x01 row unlocks a locally locked
                            // clean note: the note was unlocked elsewhere.
                            try store.pullOverwrite(
                                id: row.id, rememberedRev: local.localRev,
                                text: try decrypt(row.blob, id: row.id, key: key),
                                version: row.version, updatedAt: row.updatedAt
                            )
                        }
                    } else {
                        guard !row.deleted else { continue }
                        if let rowBlob = row.blob, NotesCrypto.blobIsLockedNote(rowBlob) {
                            try store.pullInsertLocked(
                                id: row.id, blob: rowBlob,
                                version: row.version, updatedAt: row.updatedAt
                            )
                        } else {
                            try store.pullInsert(
                                id: row.id,
                                text: try decrypt(row.blob, id: row.id, key: key),
                                version: row.version, updatedAt: row.updatedAt
                            )
                        }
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
