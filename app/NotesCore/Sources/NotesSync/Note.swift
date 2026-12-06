import Foundation

public struct Note: Identifiable, Sendable, Equatable {
    public let id: String
    public let text: String?
    /// Unix ms.
    public let updatedAt: Int
    public let blob: Data?
    public var isLocked: Bool { blob != nil }
    public var isDirty: Bool { dirty }

    /// - Complexity: O(n) in the text's length.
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
    /// The guard of every sync write: editor writes bump it, sync writes never do.
    let revision: Int
}
