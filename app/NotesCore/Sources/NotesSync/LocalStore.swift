import Foundation

/// One note as the client keeps it (PLAN.md, Client store). `isDirty` means
/// an accepted upload has not caught up with the last local edit.
public struct Note: Identifiable, Sendable, Equatable {
    public let id: String
    public var text: String
    public let deleted: Bool
    public let baseVersion: Int
    public let localRev: Int
    public let syncedRev: Int
    public let updatedAt: Int

    public var isDirty: Bool { localRev > syncedRev }

    public init(id: String, text: String, deleted: Bool, baseVersion: Int, localRev: Int, syncedRev: Int, updatedAt: Int) {
        self.id = id
        self.text = text
        self.deleted = deleted
        self.baseVersion = baseVersion
        self.localRev = localRev
        self.syncedRev = syncedRev
        self.updatedAt = updatedAt
    }
}

/// The local SQLite store (PLAN.md schema). Writes made by sync on existing
/// rows must use the compare-and-set helpers that check localRev; every other
/// caller uses the editor-facing API.
public final class LocalStore: Sendable {
    public init(path: URL) throws {
        fatalError("unimplemented (stage 4)")
    }

    /// Not-deleted notes, newest first.
    public func notes() throws -> [Note] {
        fatalError("unimplemented (stage 4)")
    }

    public func note(id: String) throws -> Note? {
        fatalError("unimplemented (stage 4)")
    }

    /// Editor-facing: inserts with baseVersion 0, dirty.
    public func createNote(id: String, text: String, now: Int) throws {
        fatalError("unimplemented (stage 4)")
    }

    /// Editor-facing: the store always holds what is on screen.
    public func setText(id: String, text: String, now: Int) throws {
        fatalError("unimplemented (stage 4)")
    }

    /// Editor-facing: baseVersion 0 removes the row; otherwise a tombstone.
    public func deleteNote(id: String, now: Int) throws {
        fatalError("unimplemented (stage 4)")
    }
}
