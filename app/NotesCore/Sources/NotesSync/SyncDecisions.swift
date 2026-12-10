import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

enum PushWrite: Equatable {
    case clean(base: Int)
    case rebase(base: Int)
    case remove
    case resurrect(content: PulledContent, base: Int, updatedAt: Int)
    case rebaseWithCopy(base: Int, copy: ConflictCopy)

    /// The note stands on the server's version now and is still dirty: its text has not gone up.
    var leavesNoteDirty: Bool {
        switch self {
        case .rebase, .rebaseWithCopy: return true
        case .clean, .remove, .resurrect: return false
        }
    }
}

struct ConflictCopy: Equatable {
    let id: String
    let text: String
    let updatedAt: Int
}

enum RowWrite: Equatable {
    case insert(id: String, content: PulledContent, base: Int, updatedAt: Int)
    case replace(id: String, revision: Int, content: PulledContent, base: Int, updatedAt: Int)
    case rebase(id: String, revision: Int, base: Int)
    case remove(id: String, revision: Int)
}

enum ResyncWrite: Equatable {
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
        if note.isDeleted {
            return .deleted
        }
        if let stored = note.blob {
            return .live(stored)
        }
        guard let text = note.text else { throw SyncEnd.cantSync }
        return .live(try NotesCrypto.encryptNote(text, id: note.id, key: key))
    }

    static func pushWrite(
        local: Note, outcome: PutNoteOutcome, key: SymmetricKey, newID: String, timeZone: TimeZone
    ) throws -> PushWrite {
        switch outcome {
        case .applied(let version):
            return local.isDeleted ? .remove : .clean(base: version)
        case .conflict(nil):
            return .rebase(base: 0)
        case .conflict(let current?):
            if current.version < local.base {
                return .rebase(base: current.version)
            }
            guard case .live(let blob) = current.content else {
                return local.isDeleted ? .remove : .rebase(base: current.version)
            }
            if NotesCrypto.isLockedNote(blob) {
                if local.isDeleted {
                    return .resurrect(content: .lockedBlob(blob), base: current.version, updatedAt: current.updatedAt)
                }
                return local.blob == blob ? .clean(base: current.version) : .rebase(base: current.version)
            }
            if local.isLocked {
                return .rebase(base: current.version)
            }
            let serverText = try text(of: blob, row: current, key: key)
            if local.isDeleted {
                return .resurrect(content: .text(serverText), base: current.version, updatedAt: current.updatedAt)
            }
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

    static func conflictCopyText(localTitle: String, serverEditedAt: Int, serverText: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let date = Date(timeIntervalSince1970: Double(serverEditedAt) / 1000)
        return "Conflicted copy of “\(localTitle)”, \(formatter.string(from: date))\n\n\(serverText)"
    }

    static func pullWrites(local: [String: Note], rows: [NoteRow], key: SymmetricKey) throws -> [RowWrite] {
        var local = local
        var writes: [RowWrite] = []
        for row in rows {
            let existing = local[row.id]
            if let existing, existing.isDirty || (row.content != .deleted && row.version == existing.base) { continue }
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
                        id: row.id, revision: existing.revision, content: content, base: row.version, updatedAt: row.updatedAt)
            case (.live(let blob), nil):
                write = .insert(
                    id: row.id, content: try content(of: blob, row: row, key: key), base: row.version, updatedAt: row.updatedAt)
            }
            writes.append(write)
            local[row.id] = applying(write, over: existing)
        }
        return writes
    }

    private static func applying(_ write: RowWrite, over existing: Note?) -> Note? {
        switch write {
        case .insert(let id, let content, let base, let updatedAt):
            return note(id: id, content: content, base: base, updatedAt: updatedAt, revision: 0)
        case .replace(let id, let revision, let content, let base, let updatedAt):
            return note(id: id, content: content, base: base, updatedAt: updatedAt, revision: revision)
        case .rebase(let id, let revision, let base):
            return existing.map {
                Note(
                    id: id, text: $0.text, updatedAt: $0.updatedAt, blob: $0.blob, isDeleted: $0.isDeleted,
                    base: base, isDirty: true, revision: revision)
            }
        case .remove:
            return nil
        }
    }

    private static func note(
        id: String, content: PulledContent, base: Int, updatedAt: Int, revision: Int
    ) -> Note {
        Note(
            id: id, text: content.text, updatedAt: updatedAt, blob: content.blob, isDeleted: false, base: base,
            isDirty: false, revision: revision)
    }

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
            throw SyncEnd.undecryptable(id: row.id, version: row.version, editedAt: row.updatedAt)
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

enum PulledContent: Equatable {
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
