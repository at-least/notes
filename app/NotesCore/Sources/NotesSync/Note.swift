import Foundation
import NotesCrypto

/// One note as the store holds it, as the app and the sync see it.
public struct Note: Identifiable, Sendable, Equatable {
    public let id: String
    /// The plaintext; nil exactly while the note is locked, so no plaintext
    /// of a locked note ever persists.
    public let text: String?
    /// The time of the last local edit (unix ms), given by the caller at
    /// each write.
    public let updatedAt: Int
    /// While locked, the stored blob (NotesCrypto locked-note format, byte 0x02); nil when unlocked.
    ///
    /// Sync uploads it verbatim.
    public let blob: Data?
    /// Locked exactly while a blob is stored: the plaintext lives only
    /// inside the blob.
    public var isLocked: Bool { blob != nil }
    /// Whether an accepted upload has caught up with the last local edit.
    public var isDirty: Bool { dirty }

    /// The title the list rows and the sync failure messages show: the
    /// first non-empty trimmed line of the text, or `New Note` when there
    /// is none.
    ///
    /// - Complexity: O(n) in the text's length; it stops at the first
    ///   non-empty line.
    public var title: String {
        guard let text else { return "New Note" }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return "New Note"
    }

    let deleted: Bool
    let baseVersion: Int
    let dirty: Bool
    /// Compare-and-set token for every guarded write: an editor write bumps
    /// it, sync writes never do, so a sync's read stays valid until an edit
    /// lands.
    ///
    /// The CHECK constraint in the file holds the locking invariant; a row
    /// that violates it cannot be read into this value.
    let revision: Int
}
