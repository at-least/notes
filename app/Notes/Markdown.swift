import Foundation
import SwiftUI

/// The Markdown decisions the iPhone toolbar, the preview and the list's
/// rows make, as functions over values.
///
/// No text view, no model: the coordinator reads the text view, decides
/// here, and writes back.
enum Markdown {
    /// The toolbar's six transformations, in the bar's order.
    enum Tool: CaseIterable {
        case heading, bold, italic, code, link, list
    }

    /// What a transformation leaves: the whole text and the selection in it.
    struct Edited: Equatable {
        let text: String
        let selection: NSRange
    }

    /// Applies one transformation to `text` with `selection` in it.
    ///
    /// Every one is an edit like a keystroke: the caller saves the result.
    /// Ranges are the text view's, UTF-16.
    static func apply(_ tool: Tool, text: String, selection: NSRange) -> Edited {
        let nsText = text as NSString
        switch tool {
        case .bold:
            return wrap(before: "**", after: "**", text: nsText, range: selection)
        case .italic:
            return wrap(before: "*", after: "*", text: nsText, range: selection)
        case .code:
            return wrap(before: "`", after: "`", text: nsText, range: selection)
        case .link:
            return link(text: nsText, range: selection)
        case .list:
            return prefixLine("- ", text: nsText, range: selection)
        case .heading:
            return toggleHeading(text: nsText, range: selection)
        }
    }

    /// Wraps the selection in `before`…`after`; with an empty selection the
    /// markers land at the caret and the caret moves between them, so typing
    /// lands inside.
    private static func wrap(before: String, after: String, text: NSString, range: NSRange) -> Edited {
        let selected = text.substring(with: range)
        let edited = text.replacingCharacters(in: range, with: before + selected + after)
        let inner = (before as NSString).length
        return Edited(
            text: edited,
            selection: NSRange(location: range.location + inner, length: (selected as NSString).length))
    }

    /// Puts `prefix` at the start of the line the caret sits on and moves the
    /// selection right by its length, keeping what it covered.
    ///
    /// No toggle: a second press inserts a second prefix.
    private static func prefixLine(_ prefix: String, text: NSString, range: NSRange) -> Edited {
        let lineStart = startOfLine(at: range.location, in: text)
        let edited = text.replacingCharacters(in: NSRange(location: lineStart, length: 0), with: prefix)
        return Edited(
            text: edited,
            selection: NSRange(location: range.location + (prefix as NSString).length, length: range.length))
    }

    /// The heading toggle, one level: a plain line gains `### `, a `### `
    /// line loses it, and any other `#`-count with a space normalizes to
    /// `### ` — so repeated taps can never stack markers into a broken
    /// heading.
    ///
    /// `#`s not followed by a space are no marker. The caret moves by the
    /// marker's change in length and never lands before the line's start.
    private static func toggleHeading(text: NSString, range: NSRange) -> Edited {
        let lineStart = startOfLine(at: range.location, in: text)
        let line = text.substring(from: lineStart)
            .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let hashes = line.prefix(while: { $0 == "#" }).count
        let isHeading = hashes > 0 && line.dropFirst(hashes).hasPrefix(" ")
        let markerLength = isHeading ? hashes + 1 : 0
        let replacement = isHeading && hashes == 3 ? "" : "### "
        let edited = (text.substring(to: lineStart) as NSString)
            .appending(replacement)
            .appending(text.substring(from: lineStart + markerLength))
        let shift = (replacement as NSString).length - markerLength
        return Edited(
            text: edited,
            selection: NSRange(location: max(lineStart, range.location + shift), length: range.length))
    }

    /// Selected text becomes the label and the selection moves onto `url` to
    /// type over; with nothing selected `[text](url)` lands at the caret with
    /// `text` selected.
    private static func link(text: NSString, range: NSRange) -> Edited {
        let selected = text.substring(with: range)
        if selected.isEmpty {
            return Edited(
                text: text.replacingCharacters(in: range, with: "[text](url)"),
                selection: NSRange(location: range.location + 1, length: 4))
        }
        return Edited(
            text: text.replacingCharacters(in: range, with: "[\(selected)](url)"),
            selection: NSRange(location: range.location + (selected as NSString).length + 2, length: 3))
    }

    private static func startOfLine(at location: Int, in text: NSString) -> Int {
        var start = location
        while start > 0, text.character(at: start - 1) != 0x0A {
            start -= 1
        }
        return start
    }

    /// One rendered line of the preview with its heading flag.
    struct Rendered: Equatable {
        let styled: AttributedString
        let isHeading: Bool
    }

    /// The preview's form of one line: inline syntax (`**bold**`, `*italic*`,
    /// `` `code` ``, `[text](url)`) through AttributedString's inline parser;
    /// a `#`–`###` heading prefix styles its whole line, loses its markers,
    /// and gets space above and below.
    ///
    /// Anything the inline parser does not know (lists, fences) stays
    /// literal, so the preview never lies about what the editor holds. A
    /// line the parser rejects renders raw — the one `try?` this keeps by
    /// design. A blank line keeps its height: an empty Text would collapse.
    static func render(line: String) -> Rendered {
        let parsed = parse(line: line)
        var styled = parsed.styled
        if parsed.headingLevel > 0 {
            // Size alone leaves a heading weaker than the text around it;
            // the weight is what makes the line scan as a heading.
            let fonts: [Font] = [.title.weight(.bold), .title2.weight(.bold), .title3.weight(.semibold)]
            styled.font = fonts[parsed.headingLevel - 1]
        }
        if styled.characters.isEmpty {
            styled = AttributedString(" ")
        }
        return Rendered(styled: styled, isHeading: parsed.headingLevel > 0)
    }

    /// The plain reading of one line.
    ///
    /// What the preview shows of it with no styling — inline markers gone, a
    /// link by its text, a heading without its `#`s. The list's rows read a
    /// note this way.
    static func plain(line: String) -> String {
        String(parse(line: line).styled.characters)
    }

    /// One parsed line: its characters, with the inline markers and a
    /// heading's `#`s gone, and the heading's level, 0 for none.
    private struct Parsed {
        var styled: AttributedString
        var headingLevel: Int
    }

    private static func parse(line: String) -> Parsed {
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
}
