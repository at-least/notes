import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

/// One sync write to one note. It lands only where the note still holds the revision it was read with: a write the app
/// made meanwhile stands, and the next sync handles the note.
struct NoteWrite: Equatable, Sendable {
    let id: String
    /// The note as read before deciding; nil when the store held none, and then `take` inserts it.
    let read: Note?
    let edit: Edit
    /// A new note, inserted only if the edit lands.
    let copy: ConflictCopy?

    /// The note stands on the server's version and waits again, or a copy waits: the same sync pushes once more.
    var leavesNoteWaiting: Bool {
        if case .rebase = edit { return true }
        return copy != nil
    }
}

enum Edit: Equatable, Sendable {
    /// The server holds what the note holds: it stands on that version and stops waiting.
    case stand(base: Int)
    /// The note keeps its content, moves onto the server's version and waits to go up again.
    case rebase(base: Int)
    /// The note takes the server's content, version and edit time, and does not wait.
    case take(Body, base: Int, editedAt: Int)
    case remove
}

struct ConflictCopy: Equatable, Sendable {
    let id: String
    let text: String
    let editedAt: Int
}

/// What an accepted upload leaves of a note the app wrote meanwhile, which keeps waiting.
enum AcceptedOverAppWrite: Equatable, Sendable {
    /// The note stands on the version its own upload made, so its next push does not meet that upload.
    case moveOnto(base: Int)
    /// A never-accepted note deleted meanwhile left no row: a delete waiting on the new version keeps the same sync's
    /// pull from bringing it back.
    case deleteWaiting(base: Int, editedAt: Int)
}

enum ResyncWrite: Equatable, Sendable {
    case none
    case started(ids: [String])
    case continued(ids: [String])
    case ended(ids: [String])
    case startedAndEnded(ids: [String])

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
    case refetchFromZero
    case stalled
    case apply(ResyncWrite)
}

struct PullPoint: Equatable, Sendable {
    var resume: Int
    var epoch: String?
    var isResyncing: Bool
}

enum SyncDecisions {
    static func keyringCheck(blob: Data, key: SymmetricKey) -> SyncEnd? {
        do {
            let matches = try NotesCrypto.keyringKeyID(blob) == NotesCrypto.keyID(for: key)
            return matches ? nil : .needsUnlock(.keyringOfAnotherKey)
        } catch {
            return .keyringUnusable
        }
    }

    static func wireContent(of note: Note, key: SymmetricKey) throws -> NoteContent {
        switch note.body {
        case .deleted: return .deleted
        case .locked(let blob): return .live(blob)
        case .text(let text): return .live(try NotesCrypto.encryptNote(text, id: note.id, key: key))
        }
    }

    /// `newID` is drawn only for a conflict copy.
    static func pushWrite(
        local: Note, outcome: PutNoteOutcome, key: SymmetricKey, timeZone: TimeZone, newID: () -> String
    ) throws(SyncEnd) -> NoteWrite {
        func write(_ edit: Edit, copy: ConflictCopy? = nil) -> NoteWrite {
            NoteWrite(id: local.id, read: local, edit: edit, copy: copy)
        }
        func copy(_ text: String, datedBy row: NoteRow) -> ConflictCopy {
            ConflictCopy(
                id: newID(),
                text: conflictCopyText(
                    localTitle: Note.title(of: local.text), serverEditedAt: row.updatedAt, copied: text, timeZone: timeZone),
                editedAt: row.updatedAt)
        }
        switch outcome {
        case .applied(let version):
            return write(local.isDeleted ? .remove : .stand(base: version))
        case .conflict(nil):
            return write(.rebase(base: 0))
        case .conflict(let current?):
            let version = current.version
            if version < local.base { return write(.rebase(base: version)) }
            switch (local.body, current.content) {
            case (.deleted, .deleted):
                return write(.remove)
            case (_, .deleted):
                return write(.rebase(base: version))
            case (.deleted, .live(let blob)):
                return write(.take(try body(of: blob, row: current, key: key), base: version, editedAt: current.updatedAt))
            case (.locked(let held), .live(let blob)):
                return write(held == blob ? .stand(base: version) : .rebase(base: version))
            case (.text(let text), .live(let blob)) where NotesCrypto.isLockedNote(blob):
                return write(.take(.locked(blob), base: version, editedAt: current.updatedAt), copy: copy(text, datedBy: current))
            case (.text(let text), .live(let blob)):
                let serverText = try open(blob, row: current, key: key)
                if serverText == text { return write(.stand(base: version)) }
                return write(.rebase(base: version), copy: copy(serverText, datedBy: current))
            }
        }
    }

    /// `current` is the note as the store holds it now; a note no longer on the version sent is left as it is.
    static func acceptedOverAppWrite(sent: Note, current: Note?, version: Int) -> AcceptedOverAppWrite? {
        guard let current else {
            return sent.base == 0 ? .deleteWaiting(base: version, editedAt: sent.updatedAt) : nil
        }
        return current.base == sent.base ? .moveOnto(base: version) : nil
    }

    static func conflictCopyText(localTitle: String, serverEditedAt: Int, copied: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let date = Date(timeIntervalSince1970: Double(serverEditedAt) / 1000)
        return "Conflicted copy of “\(localTitle)”, \(formatter.string(from: date))\n\n\(copied)"
    }

    /// A row is opened only when its content is taken: a row the page leaves alone cannot end the run.
    static func pullWrites(local: [String: Note], rows: [NoteRow], key: SymmetricKey) throws(SyncEnd) -> [NoteWrite] {
        var local = local
        var writes: [NoteWrite] = []
        for row in rows {
            let existing = local[row.id]
            if existing?.isDirty == true { continue }
            let edit: Edit
            if let existing, row.version < existing.base {
                edit = .rebase(base: row.version)
            } else {
                switch (row.content, existing) {
                case (.deleted, nil):
                    continue
                case (.deleted, _?):
                    edit = .remove
                case (.live, let existing?) where row.version == existing.base:
                    continue
                case (.live(let blob), _):
                    edit = .take(try body(of: blob, row: row, key: key), base: row.version, editedAt: row.updatedAt)
                }
            }
            let write = NoteWrite(id: row.id, read: existing, edit: edit, copy: nil)
            writes.append(write)
            local[row.id] = applying(write)
        }
        return writes
    }

    /// The note as the store holds it once `write` lands.
    private static func applying(_ write: NoteWrite) -> Note? {
        let read = write.read
        switch write.edit {
        case .take(let body, let base, let editedAt):
            return Note(
                id: write.id, body: body, updatedAt: editedAt, base: base, isDirty: false,
                revision: read?.revision ?? Note.syncInsertRevision)
        case .stand(let base):
            return read?.moved(onto: base, waiting: false)
        case .rebase(let base):
            return read?.moved(onto: base, waiting: true)
        case .remove:
            return nil
        }
    }

    private static func body(of blob: Data, row: NoteRow, key: SymmetricKey) throws(SyncEnd) -> Body {
        NotesCrypto.isLockedNote(blob) ? .locked(blob) : .text(try open(blob, row: row, key: key))
    }

    private static func open(_ blob: Data, row: NoteRow, key: SymmetricKey) throws(SyncEnd) -> String {
        do {
            return try NotesCrypto.decryptNote(blob, id: row.id, key: key)
        } catch {
            throw .undecryptable(id: row.id, version: row.version, editedAt: row.updatedAt)
        }
    }

    static func walkPlan(point: PullPoint, since: Int, page: ChangesResponse) -> WalkPlan {
        let flipped = page.epoch != point.epoch
        if flipped && since != 0 { return .refetchFromZero }
        if page.hasMore && page.next == since { return .stalled }
        let ids = page.notes.map(\.id)
        if flipped {
            return .apply(page.hasMore ? .started(ids: ids) : .startedAndEnded(ids: ids))
        }
        guard point.isResyncing else { return .apply(.none) }
        return .apply(page.hasMore ? .continued(ids: ids) : .ended(ids: ids))
    }
}

extension Note {
    fileprivate func moved(onto base: Int, waiting: Bool) -> Note {
        Note(id: id, body: body, updatedAt: updatedAt, base: base, isDirty: waiting, revision: revision)
    }
}
