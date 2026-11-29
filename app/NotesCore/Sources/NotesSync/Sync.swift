import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

/// What a finished sync wants the app to know.
///
/// Only the displayed cases
/// survive: `.failed` carries the attention message, `.needsUnlock` asks for
/// the Keychain. A healthy or offline sync reports `.idle` — the app shows
/// nothing for either.
public enum SyncStatus: Equatable, Sendable {
    case idle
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

    private enum Stop: Error {
        case decryptFailed
    }

    /// The message for a sync that stopped without a more specific cause.
    ///
    /// The sync always retries on its triggers; the sentence says so.
    private static let couldNotSync = "Notes couldn't sync. It will try again."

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
            return .failed(Self.couldNotSync)
        }
        do {
            // Stale key: the keyring's key_id tells whether the Keychain key
            // is the current one without decrypting a note. The app deletes
            // the Keychain item on .needsUnlock; local plaintext stays and
            // dirty notes upload after unlock.
            guard case .present(let keyring) = try await api.getKeyring() else { return .needsUnlock }
            let serverKeyID = try? NotesCrypto.keyringKeyID(keyring.blob)
            guard serverKeyID == NotesCrypto.keyID(for: key) else { return .needsUnlock }

            let pushed = try await push(key: key)
            try await pull(key: key)
            // The 413 message wins over the 400: it tells the user a way
            // out. Each names its own note's title.
            if let title = pushed.tooLargeTitle {
                return .failed("“\(title)” is too large to sync. Shorten it or split it.")
            }
            if let title = pushed.badRequestTitle {
                return .failed("“\(title)” couldn't sync. It will try again.")
            }
            return .idle
        } catch Stop.decryptFailed {
            return .failed("A note couldn't be decrypted.")
        } catch let error as NotesAPIError {
            return Self.status(for: error)
        } catch {
            return .failed(Self.couldNotSync)
        }
    }

    private static func status(for error: NotesAPIError) -> SyncStatus {
        switch error {
        case .network:
            // Offline is deliberately silent, like a healthy sync.
            return .idle
        case .serverError, .badResponse:
            return .failed("Notes couldn't sync. The server had a problem. It will try again.")
        case .badRequest, .tooLarge:
            // These are handled where they are thrown; reaching the boundary
            // means a rule was applied in the wrong place.
            return .failed(Self.couldNotSync)
        }
    }

    // MARK: push

    /// Returns the title of the first note that failed with 400 and of the
    /// first that failed with 413 (nil when none did); the sync continues
    /// with the next note.
    private func push(key: SymmetricKey) async throws -> (badRequestTitle: String?, tooLargeTitle: String?) {
        var badRequestTitle: String?
        var tooLargeTitle: String?
        for note in try store.dirtyNotes() {
            let content: NoteContent
            if note.deleted {
                content = .deleted
            } else if note.isLocked {
                // A locked note uploads its stored blob verbatim; the master
                // key never touches it.
                guard let stored = note.blob else {
                    fatalError("locked dirty note \(note.id) has no blob: store bug")
                }
                content = .live(stored)
            } else {
                guard let text = note.text else {
                    fatalError("unlocked dirty note \(note.id) has no text: store bug")
                }
                content = .live(try NotesCrypto.encryptNote(text, id: note.id, key: key))
            }
            do {
                let outcome = try await api.putNote(id: note.id, baseVersion: note.baseVersion, content: content)
                switch outcome {
                case .applied(let version):
                    try store.pushAccepted(note, version: version)
                case .conflict(let current):
                    try resolvePushConflict(note: note, current: current, key: key)
                }
            } catch let error as NotesAPIError {
                switch error {
                case .tooLarge:
                    tooLargeTitle = tooLargeTitle ?? note.title
                case .badRequest:
                    badRequestTitle = badRequestTitle ?? note.title
                case .network, .serverError, .badResponse:
                    // Nothing is lost; the next trigger retries.
                    throw error
                }
            }
        }
        return (badRequestTitle: badRequestTitle, tooLargeTitle: tooLargeTitle)
    }

    private func resolvePushConflict(note: Note, current: NoteRow?, key: SymmetricKey) throws {
        guard let current else {
            // The server database was restored: rebase on nothing, the push
            // goes up again as a create.
            try store.pushStaleBase(note, baseVersion: 0)
            return
        }
        if current.version < note.baseVersion {
            try store.pushStaleBase(note, baseVersion: current.version)
            return
        }
        if current.deleted {
            if note.deleted {
                try store.pullRemove(note)
            } else {
                // edited | deleted: local text wins; the next push undeletes.
                try store.pushStaleBase(note, baseVersion: current.version)
            }
            return
        }
        guard let serverBlob = current.blob else { throw Stop.decryptFailed }
        if note.isLocked || NotesCrypto.isLockedNote(serverBlob) {
            // A locked side holds nothing the master key can read, so the
            // lost-200 text comparison and the conflict copy cannot run. The
            // stored blobs decide: equal blobs mean the earlier upload was
            // accepted and only its response went missing; otherwise the
            // server moved and the note rebases onto current.version and
            // stays dirty — both versions survive in the server's revisions
            // table.
            if note.isLocked, serverBlob == note.blob {
                try store.pushAccepted(note, version: current.version)
            } else {
                try store.pushStaleBase(note, baseVersion: current.version)
            }
            return
        }
        let currentText = try decrypt(serverBlob, id: current.id, key: key)
        // Lost 200: the server already holds exactly what was sent, so the
        // earlier attempt was accepted and only its response went missing.
        if currentText == note.text {
            try store.pushAccepted(note, version: current.version)
            return
        }
        if note.deleted {
            // deleted | edited: server text wins, clean.
            try store.pullOverwrite(
                note, version: current.version, updatedAt: current.updatedAt, content: .text(currentText))
        } else {
            // edited | edited: the original note keeps the local text; the
            // server text goes into a conflict copy (a new note, base 0).
            try store.pushStaleBase(note, baseVersion: current.version)
            try store.createNote(
                id: UUID().uuidString.lowercased(),
                text: Self.conflictCopyText(
                    localTitle: note.title, serverText: currentText, updatedAt: current.updatedAt),
                now: current.updatedAt
            )
        }
    }

    private static func conflictCopyText(localTitle: String, serverText: String, updatedAt: Int) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let date = Date(timeIntervalSince1970: Double(updatedAt) / 1000)
        return "Conflicted copy of “\(localTitle)”, \(formatter.string(from: date))\n\n\(serverText)"
    }

    // MARK: pull

    private func pull(key: SymmetricKey) async throws {
        var knownEpoch = try store.pullEpoch
        var since = (try store.pullCursor) ?? 0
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
                            try store.markLocalNewer(local, version: row.version)
                            continue
                        }
                        if row.deleted {
                            try store.pullRemove(local)
                            continue
                        }
                    } else {
                        guard !row.deleted else { continue }
                    }
                    // A locked row (0x02) stores verbatim, without the master
                    // key; it also replaces a locally locked clean note with
                    // the server's newer blob. A format-0x01 row decrypts
                    // into text, which unlocks a locally locked clean note.
                    let content: PulledContent
                    if let rowBlob = row.blob, NotesCrypto.isLockedNote(rowBlob) {
                        content = .lockedBlob(rowBlob)
                    } else {
                        content = .text(try decrypt(row.blob, id: row.id, key: key))
                    }
                    if let local {
                        try store.pullOverwrite(
                            local, version: row.version, updatedAt: row.updatedAt, content: content)
                    } else {
                        try store.pullInsert(
                            id: row.id, version: row.version, updatedAt: row.updatedAt, content: content)
                    }
                }
                // cursor and epoch commit together with the page's rows.
                try store.setPullCursor(page.next)
                try store.setPullEpoch(page.epoch)
            }
            more = page.more
            since = page.next
        }
        if fullResync {
            // Clean uploaded notes the pull never returned were lost in the
            // restore: re-create them on the next push.
            for note in try store.cleanSyncedNotes() where !seenIDs.contains(note.id) {
                try store.markLocalNewer(note, version: 0)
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
