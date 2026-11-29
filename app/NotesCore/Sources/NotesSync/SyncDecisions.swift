import Foundation
import NotesAPI

/// The local row a pull decision sees: everything the decision needs, and
/// the revision its write must compare-and-set against.
struct FoldedNote: Equatable {
    let isDirty: Bool
    let baseVersion: Int
    let revision: Int
}

/// A conflict row's readable side, prepared by the engine before deciding: a
/// locked-format row carries its bytes — no decryption is attempted; an
/// ordinary row carries its decrypted text, or the sync ends with the
/// decrypt message.
enum ServerContent: Equatable {
    case locked(Data)
    case text(String)
}

/// What the push does with one note's answer.
enum PushPlan: Equatable {
    /// Accepted at `version`: the base moves and the note goes clean — or,
    /// when the upload was a tombstone, the row is removed outright: the
    /// delete landed and the row's job is done.
    case ack(version: Int)
    /// Rebase onto `baseVersion` and stay dirty: the server is behind, or
    /// its row holds nothing readable. Nothing is copied or lost.
    case rebase(baseVersion: Int)
    /// The server's text wins, clean: a local delete lost against an edit.
    case takeServer(text: String, version: Int, editedAt: Int)
    /// Both sides deleted: the row is removed outright.
    case remove
    /// Both edited: the original keeps the local text, rebased and dirty;
    /// the server text survives in a conflict copy written in the same
    /// transaction.
    case rebaseWithCopy(baseVersion: Int, copy: ConflictCopy)
}

/// The conflict copy: a new note with a fresh id, never uploaded, its edit
/// time the server row's — so the rule cannot loop.
struct ConflictCopy: Equatable {
    let id: String
    let text: String
    let editedAt: Int
}

/// What the pull does with one fetched row.
enum PullPlan: Equatable {
    /// A dirty local note is never touched by a pull — its push resolves it.
    case nothing
    /// A row for no local note.
    case insert(version: Int)
    /// The server row is older than the local base — the server lost newer
    /// data: the local content is kept, the note becomes dirty on the older
    /// base, and the next push re-uploads it.
    case keepLocal(version: Int)
    /// The server deleted what the local row still holds, at or past its base.
    case remove
    /// The row's content replaces a clean local note's.
    case replace(version: Int)
}

/// Every branch of the sync's behavior, as pure functions over values: no
/// store, no network, no clock behind them, so each table is testable
/// without any of the three.
enum SyncDecisions {
    /// One table for every push answer.
    ///
    /// A no-row conflict means a restored server database: the note rebases
    /// onto nothing — the next push creates (a living note) or lands the
    /// delete at base 0 (a tombstone, removed once accepted). The older-row
    /// check comes before every shape branch: an older server row, including
    /// an older delete, is the server having lost newer data.
    static func pushPlan(note: Note, outcome: PutNoteOutcome, server: ServerContent?, copyID: String) -> PushPlan {
        switch outcome {
        case .applied(let version):
            return note.deleted ? .remove : .ack(version: version)
        case .conflict(let current):
            guard let current else { return .rebase(baseVersion: 0) }
            if current.version < note.baseVersion {
                return .rebase(baseVersion: current.version)
            }
            if current.deleted {
                if note.deleted { return .remove }
                // Local text wins; the next push undeletes.
                return .rebase(baseVersion: current.version)
            }
            switch server {
            case .none:
                // Unreachable from the wire — a living conflict row always
                // carries a blob — but the same answer as a locked-format
                // row: nothing readable, so rebase without a copy.
                return .rebase(baseVersion: current.version)
            case .locked(let serverBlob):
                // A locked side holds nothing the master key can read, so
                // the lost-race text comparison and the conflict copy
                // cannot run — the stored blobs decide. Equal blobs mean
                // the earlier upload was accepted and only its response
                // went missing.
                if note.isLocked, serverBlob == note.blob {
                    return .ack(version: current.version)
                }
                return .rebase(baseVersion: current.version)
            case .text(let serverText):
                // Lost 200: the server already holds exactly what was sent,
                // so the earlier attempt was accepted and only its response
                // went missing. A locked note holds no plaintext to compare,
                // so the lost-race comparison and the copy cannot run for it.
                if !note.deleted, !note.isLocked, serverText == note.text {
                    return .ack(version: current.version)
                }
                if note.deleted {
                    return .takeServer(text: serverText, version: current.version, editedAt: current.updatedAt)
                }
                if note.isLocked {
                    return .rebase(baseVersion: current.version)
                }
                return .rebaseWithCopy(
                    baseVersion: current.version,
                    copy: ConflictCopy(
                        id: copyID,
                        text: conflictCopyText(
                            localTitle: note.title, serverEditedAt: current.updatedAt, serverText: serverText),
                        editedAt: current.updatedAt))
            }
        }
    }

    /// The copy's text: exactly the pinned format, the date the server row's
    /// edit time in the device's local time, numeric form.
    static func conflictCopyText(localTitle: String, serverEditedAt: Int, serverText: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let date = Date(timeIntervalSince1970: Double(serverEditedAt) / 1000)
        return "Conflicted copy of “\(localTitle)”, \(formatter.string(from: date))\n\n\(serverText)"
    }

    /// One table for every fetched row.
    ///
    /// A dirty local note is never touched by a pull; an older row — delete
    /// included — keeps the local content, dirty on the older base.
    static func pullPlan(local: FoldedNote?, rowDeleted: Bool, rowVersion: Int) -> PullPlan {
        if rowDeleted {
            guard let local else { return .nothing }
            if local.isDirty { return .nothing }
            if rowVersion < local.baseVersion { return .keepLocal(version: rowVersion) }
            return .remove
        }
        guard let local else { return .insert(version: rowVersion) }
        if local.isDirty { return .nothing }
        if rowVersion < local.baseVersion { return .keepLocal(version: rowVersion) }
        return .replace(version: rowVersion)
    }
}
