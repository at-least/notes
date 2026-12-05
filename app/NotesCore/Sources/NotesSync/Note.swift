import Foundation
import NotesCrypto

/// One note as the store holds it, as the app and the sync see it.
public struct Note: Identifiable, Sendable, Equatable {
    public let id: String
    /// The plaintext; nil exactly while the note is locked and on a
    /// tombstone, so no plaintext of a locked note ever persists.
    public let text: String?
    /// The time of the last edit (unix ms): the caller's at each editor
    /// write, the server row's on a pull.
    public let updatedAt: Int
    /// While locked, the stored blob (NotesCrypto locked-note format, byte 0x02); nil when unlocked.
    ///
    /// Sync uploads it verbatim.
    public let blob: Data?
    public var isLocked: Bool { blob != nil }
    /// Whether an accepted upload has caught up with the last local edit.
    public var isDirty: Bool { dirty }

    /// The note's title, as the sync failure messages and the conflict copy
    /// show it.
    ///
    /// The first non-empty trimmed line of the text as written, or `New Note`
    /// when there is none. The list's rows show it without its Markdown
    /// markers.
    ///
    /// - Complexity: O(n) where n is the text's length.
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
    let base: Int
    let dirty: Bool
    /// Compare-and-set token for every guarded write: an editor write bumps
    /// it, sync writes never do, so a sync's read stays valid until an edit
    /// lands.
    let revision: Int
}
