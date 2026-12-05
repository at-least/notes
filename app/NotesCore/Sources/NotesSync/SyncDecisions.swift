import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

/// What one push answer writes on the local row, decided before anything is
/// written.
enum PushWrite: Equatable {
    /// Accepted at `base`: the base moves and the note goes clean.
    case clean(base: Int)
    /// The base moves and the note stays dirty: the server is behind, or its
    /// row holds nothing to copy. Nothing is lost.
    case rebase(base: Int)
    /// The delete landed: the row goes.
    case remove
    /// The server's text wins over a local delete: the note is living again,
    /// clean, at the server's edit time.
    case resurrect(text: String, base: Int, updatedAt: Int)
    /// Both edited: the local text stays, rebased and dirty, and the server
    /// text survives in a conflict copy — both in one transaction.
    case rebaseWithCopy(base: Int, copy: ConflictCopy)
}

/// The conflict copy: a new note with a fresh id, never uploaded, its edit
/// time the server row's — so the rule cannot loop.
struct ConflictCopy: Equatable {
    let id: String
    let text: String
    let updatedAt: Int
}

/// What one pulled row writes, with the revision its write compares against.
enum RowWrite: Equatable {
    case insert(id: String, text: String?, blob: Data?, base: Int, updatedAt: Int)
    case replace(id: String, revision: Int, text: String?, blob: Data?, base: Int, updatedAt: Int)
    /// The row is older than the local base (the server lost newer data):
    /// the local content stays, dirty on the older base.
    case rebase(id: String, revision: Int, base: Int)
    case remove(id: String, revision: Int)
}

/// The full-resync bookkeeping a page's transaction carries.
enum ResyncWrite: Equatable {
    /// An ordinary page: the flag and the list are not touched.
    case none
    /// The first page of a walk: the list starts with this page's ids, the
    /// flag is set.
    case started(ids: [String])
    /// A later page: the ids are added.
    case continued(ids: [String])
    /// The last page: the ids are added, the sweep runs, the flag and the
    /// list are cleared.
    case ended(ids: [String])
    /// A walk of one page: `started` and `ended` together.
    case startedAndEnded(ids: [String])

    /// Whether the walk still has pages to come.
    var walkContinues: Bool {
        switch self {
        case .started, .continued:
            return true
        case .none, .ended, .startedAndEnded:
            return false
        }
    }
}

enum WalkPlan: Equatable {
    /// The epoch flipped after the walk had left 0: the page is dropped and
    /// the pull asks from 0 — the walk restarts from the beginning.
    case refetchFromZero
    /// The page says more and does not advance: the walk would ask the
    /// server for it forever, so the sync ends as a server problem.
    case stalled
    case apply(ResyncWrite)
}

/// The pull's standing in the file: read once when the pull starts, then
/// carried as a value — the sync is the only writer of these keys.
struct PullPoint: Equatable, Sendable {
    /// Where the pull stands on the server's sequence; 0 before the first
    /// page.
    var resume: Int
    /// The epoch `resume` belongs to; nil before the first page, which makes
    /// the first sync a full resync.
    var epoch: String?
    /// A full resync walk is unfinished: the flag and the ids persist in the
    /// file, so a sync interrupted mid-walk resumes it instead of dropping
    /// its sweep.
    var pending: Bool
}

/// Every rule of a sync, as functions over values.
///
/// No store, no network and no clock stand behind them, so each is testable
/// without any of the three. They return what to write; the store writes it.
enum SyncDecisions {
    /// The keyring check (PLAN "Stale key").
    ///
    /// The keyring's key id must be the master key's, read without
    /// decrypting a note. A blob that does not parse is its own end: the
    /// key may be the current one, so the item is kept.
    static func keyringCheck(blob: Data, key: SymmetricKey) -> SyncEnd? {
        do {
            return try NotesCrypto.keyringKeyID(blob) == NotesCrypto.keyID(for: key) ? nil : .needsUnlock
        } catch {
            return .keyringUnusable
        }
    }

    /// What a note's push sends.
    ///
    /// A tombstone sends a delete; a locked note its stored blob verbatim,
    /// which the master key never touches; a plain note its text under the
    /// key.
    static func wireContent(of note: Note, key: SymmetricKey) throws -> NoteContent {
        if note.deleted {
            return .deleted
        }
        if let stored = note.blob {
            return .live(stored)
        }
        guard let text = note.text else { throw SyncEnd.cantSync }
        return .live(try NotesCrypto.encryptNote(text, id: note.id, key: key))
    }

    /// The answer table of one pushed note.
    ///
    /// A no-row conflict means a restored server database: the note rebases
    /// onto nothing — the next push creates (a living note) or lands the
    /// delete at base 0 (a tombstone, removed once accepted). The older-row
    /// check comes before every shape branch: an older server row, including
    /// an older delete, is the server having lost newer data. The conflict
    /// row's text is decrypted only by the rows that read it, so a locked
    /// local note against an ordinary server row never needs the key.
    static func pushWrite(
        local: Note, outcome: PutNoteOutcome, key: SymmetricKey, newID: String, timeZone: TimeZone
    ) throws -> PushWrite {
        switch outcome {
        case .applied(let version):
            return local.deleted ? .remove : .clean(base: version)
        case .conflict(nil):
            return .rebase(base: 0)
        case .conflict(let current?):
            if current.version < local.base {
                return .rebase(base: current.version)
            }
            guard case .live(let blob) = current.content else {
                // Local text wins; the next push undeletes.
                return local.deleted ? .remove : .rebase(base: current.version)
            }
            if NotesCrypto.isLockedNote(blob) {
                // A locked side holds nothing the master key can read, so
                // the lost-race comparison and the copy cannot run — the
                // stored blobs decide. Equal blobs mean the earlier upload
                // was accepted and only its response went missing.
                return local.blob == blob ? .clean(base: current.version) : .rebase(base: current.version)
            }
            // A locked local note holds no plaintext to compare, and the
            // copy cannot run for it: rebased, and the row never decrypted.
            if local.isLocked {
                return .rebase(base: current.version)
            }
            let serverText = try text(of: blob, row: current, key: key)
            if local.deleted {
                return .resurrect(text: serverText, base: current.version, updatedAt: current.updatedAt)
            }
            // Lost 200: the server already holds exactly what was sent.
            if serverText == local.text {
                return .clean(base: current.version)
            }
            return .rebaseWithCopy(
                base: current.version,
                copy: ConflictCopy(
                    id: newID,
                    text: conflictCopyText(
                        localTitle: local.title, serverEditedAt: current.updatedAt, serverText: serverText,
                        timeZone: timeZone),
                    updatedAt: current.updatedAt))
        }
    }

    /// The copy's text, exactly the pinned format: its date is the server
    /// row's edit time in the device's local time, numeric to the minute —
    /// and stored with that zone's minute, which a conflict resolved in
    /// another zone keeps.
    static func conflictCopyText(localTitle: String, serverEditedAt: Int, serverText: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let date = Date(timeIntervalSince1970: Double(serverEditedAt) / 1000)
        return "Conflicted copy of “\(localTitle)”, \(formatter.string(from: date))\n\n\(serverText)"
    }

    /// The row table of one pulled page.
    ///
    /// Every row is decided against what the earlier rows of the page leave,
    /// in order, before anything is written. A row that decides nothing is
    /// left out.
    ///
    /// A clean note already on the row's version is the device's own upload
    /// come back: the pull leaves it alone, so the device's `updatedAt`
    /// stands (safe because the server's versions are monotonic).
    static func pullWrites(local: [String: Note], rows: [NoteRow], key: SymmetricKey) throws -> [RowWrite] {
        var local = local
        var writes: [RowWrite] = []
        for row in rows {
            let existing = local[row.id]
            // Left alone: a dirty note, which its push resolves, and a clean
            // one already on a living row's version, this device's own
            // upload. A deleted row at the same version is still a delete.
            if let existing, existing.dirty || (row.content != .deleted && row.version == existing.base) { continue }
            let write: RowWrite
            switch (row.content, existing) {
            case (.deleted, nil):
                continue
            case (.deleted, let existing?):
                write =
                    row.version < existing.base
                    ? .rebase(id: row.id, revision: existing.revision, base: row.version)
                    : .remove(id: row.id, revision: existing.revision)
            case (.live(let blob), let existing?):
                let content = try content(of: blob, row: row, key: key)
                write =
                    row.version < existing.base
                    ? .rebase(id: row.id, revision: existing.revision, base: row.version)
                    : .replace(
                        id: row.id, revision: existing.revision, text: content.text, blob: content.blob,
                        base: row.version, updatedAt: row.updatedAt)
            case (.live(let blob), nil):
                let content = try content(of: blob, row: row, key: key)
                write = .insert(
                    id: row.id, text: content.text, blob: content.blob, base: row.version, updatedAt: row.updatedAt)
            }
            writes.append(write)
            local[row.id] = applying(write, over: existing)
        }
        return writes
    }

    /// The local row a page's write leaves, or nil when it removes the row.
    private static func applying(_ write: RowWrite, over existing: Note?) -> Note? {
        switch write {
        case .insert(let id, let text, let blob, let base, let updatedAt):
            return Note(
                id: id, text: text, updatedAt: updatedAt, blob: blob, deleted: false, base: base, dirty: false,
                revision: 0)
        case .replace(let id, let revision, let text, let blob, let base, let updatedAt):
            return Note(
                id: id, text: text, updatedAt: updatedAt, blob: blob, deleted: false, base: base, dirty: false,
                revision: revision)
        case .rebase(let id, let revision, let base):
            // The content is the row's own; the table rebases only against one.
            return existing.map {
                Note(
                    id: id, text: $0.text, updatedAt: $0.updatedAt, blob: $0.blob, deleted: $0.deleted,
                    base: base, dirty: true, revision: revision)
            }
        case .remove:
            return nil
        }
    }

    /// Returns what a living row's blob carries, by the blob rule.
    ///
    /// A blob that starts with 0x02 is the note's locked blob, stored
    /// verbatim — the master key never touches it; any other is text under the
    /// key. One the key cannot open ends the sync, named by the row's arrival.
    private static func content(of blob: Data, row: NoteRow, key: SymmetricKey) throws -> PulledContent {
        if NotesCrypto.isLockedNote(blob) {
            return .lockedBlob(blob)
        }
        return .text(try text(of: blob, row: row, key: key))
    }

    private static func text(of blob: Data, row: NoteRow, key: SymmetricKey) throws -> String {
        do {
            return try NotesCrypto.decryptNote(blob, id: row.id, key: key)
        } catch {
            throw SyncEnd.undecryptable(row.updatedAt)
        }
    }

    /// The walk step of one page.
    ///
    /// A seven-row table over the point, the page's `since` and the page. A
    /// second flip during a walk lands on the first row too, and the page
    /// from 0 restarts the list. A page dropped for its epoch is never judged
    /// stalled: the page from 0 is.
    static func walkPlan(point: PullPoint, since: Int, page: ChangesResponse) -> WalkPlan {
        let flipped = page.epoch != point.epoch
        if flipped && since != 0 { return .refetchFromZero }
        if page.more && page.next == since { return .stalled }
        let ids = page.notes.map(\.id)
        if flipped {
            return .apply(page.more ? .started(ids: ids) : .startedAndEnded(ids: ids))
        }
        guard point.pending else { return .apply(.none) }
        return .apply(page.more ? .continued(ids: ids) : .ended(ids: ids))
    }
}

/// What a pulled row carries: plaintext decrypted from an ordinary (0x01)
/// blob, or a locked blob (0x02) stored verbatim — exactly one, never both.
private enum PulledContent {
    case text(String)
    case lockedBlob(Data)

    var text: String? {
        if case .text(let plain) = self { return plain }
        return nil
    }

    var blob: Data? {
        if case .lockedBlob(let stored) = self { return stored }
        return nil
    }
}
