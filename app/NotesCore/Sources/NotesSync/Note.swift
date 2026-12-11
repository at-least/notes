import Foundation

/// What a note holds: the three columns `text`, `blob` and `deleted` are read into it in one place, the store's row
/// reader.
enum Body: Equatable, Sendable {
    case text(String)
    case locked(Data)
    /// A delete waiting to upload: an accepted delete removes the row.
    case deleted
}

public struct Note: Identifiable, Sendable, Equatable {
    public let id: String
    let body: Body
    public let updatedAt: Int
    let base: Int
    public let isDirty: Bool
    let revision: Int

    public var text: String? {
        guard case .text(let text) = body else { return nil }
        return text
    }

    public var blob: Data? {
        guard case .locked(let blob) = body else { return nil }
        return blob
    }

    public var isLocked: Bool { blob != nil }
    var isDeleted: Bool { body == .deleted }

    /// The revision of a row the sync inserts (a pulled note, a conflict copy, the first-upload tombstone). The app's
    /// writes take 1 and up from the store's counter, never a value used before, so a sync's guard read before an
    /// app write never matches the row that write left; the pull's own later rows for a note it inserted match this.
    static let syncInsertRevision = 0

    /// The first non-empty line as the list shows it, read without its Markdown markers.
    ///
    /// A line that reads blank that way (`[](url)`) stays as written. Sync's sentences and the conflict copy's line
    /// quote this same name.
    ///
    /// - Complexity: O(n) in the length of the text.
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
    /// The anchored style describes its anchor as seen from the date it formats: the edit time is the anchor, `now`
    /// the date formatted.
    public static func relativeDate(of editedAt: Int, now: Int, locale: Locale, calendar: Calendar) -> String {
        var style = Date.AnchoredRelativeFormatStyle(anchor: date(milliseconds: editedAt), presentation: .named)
        style.locale = locale
        style.calendar = calendar
        return style.format(date(milliseconds: now))
    }

    private static func date(milliseconds: Int) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }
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
