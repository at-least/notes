import Foundation

public struct Note: Identifiable, Sendable, Equatable {
    public let id: String
    public let text: String?
    public let updatedAt: Int
    public let blob: Data?
    public var isLocked: Bool { blob != nil }

    /// The first non-empty line as the list shows it, read without its Markdown markers.
    ///
    /// A line that reads blank that way (`[](url)`) stays as written. Sync's sentences and the conflict copy's line
    /// quote this same name.
    ///
    /// - Complexity: O(n) in the length of the text.
    public var title: String {
        Self.title(of: text)
    }

    public static func title(of text: String?) -> String {
        guard let text else { return "New Note" }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let plain = InlineMarkdown.plain(line: trimmed)
                return plain.isEmpty ? trimmed : plain
            }
        }
        return "New Note"
    }

    /// The one way a note's edit date is written: the list's row, the left-notes sentence and sync's sentences name
    /// a note by it, so a note is found by what its row says.
    ///
    /// The relative style reads Foundation's own clock: its anchored style describes the anchor relative to the date
    /// (measured 2026-12-02), so it cannot stand in.
    public static func relativeDate(of editedAt: Int, locale: Locale, calendar: Calendar) -> String {
        var style = Date.RelativeFormatStyle(presentation: .named)
        style.locale = locale
        style.calendar = calendar
        return Date(timeIntervalSince1970: Double(editedAt) / 1000).formatted(style)
    }

    let isDeleted: Bool
    let base: Int
    public let isDirty: Bool
    let revision: Int
}

/// One line of Markdown as the app reads it: inline syntax (AttributedString's inline parser) and a `#`–`###` heading
/// marker; lists and fences stay literal.
public enum InlineMarkdown {
    public struct Parsed: Sendable {
        public var styled: AttributedString
        /// The heading's level, its count of `#` markers, 1 to 3; 0 for a line that is no heading.
        public var headingLevel: Int
    }

    public static func parse(line: String) -> Parsed {
        var styled =
            (try? AttributedString(
                markdown: line,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            )) ?? AttributedString(line)
        let markers = line.prefix(while: { $0 == "#" })
        var headingLevel = 0
        if (1...3).contains(markers.count), line.dropFirst(markers.count).hasPrefix(" ") {
            styled.removeSubrange(
                styled.startIndex..<styled.index(styled.startIndex, offsetByCharacters: markers.count + 1))
            headingLevel = markers.count
        }
        return Parsed(styled: styled, headingLevel: headingLevel)
    }

    /// The line's text with no `#`, `**`, `*` or backtick markers, a link by its text.
    public static func plain(line: String) -> String {
        String(parse(line: line).styled.characters)
    }
}
