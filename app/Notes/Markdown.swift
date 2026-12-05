import Foundation
import SwiftUI

enum Markdown {
    enum Tool: CaseIterable {
        case heading, bold, italic, code, link, list
    }

    struct Edited: Equatable {
        let text: String
        let selection: NSRange
    }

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

    private static func wrap(before: String, after: String, text: NSString, range: NSRange) -> Edited {
        let selected = text.substring(with: range)
        let edited = text.replacingCharacters(in: range, with: before + selected + after)
        let inner = (before as NSString).length
        return Edited(
            text: edited,
            selection: NSRange(location: range.location + inner, length: (selected as NSString).length))
    }

    private static func prefixLine(_ prefix: String, text: NSString, range: NSRange) -> Edited {
        let lineStart = startOfLine(at: range.location, in: text)
        let edited = text.replacingCharacters(in: NSRange(location: lineStart, length: 0), with: prefix)
        return Edited(
            text: edited,
            selection: NSRange(location: range.location + (prefix as NSString).length, length: range.length))
    }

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

    struct Rendered: Equatable {
        let styled: AttributedString
        let isHeading: Bool
    }

    static func render(line: String) -> Rendered {
        let parsed = parse(line: line)
        var styled = parsed.styled
        if parsed.headingLevel > 0 {
            // Size alone leaves a heading weaker than the text around it.
            let fonts: [Font] = [.title.weight(.bold), .title2.weight(.bold), .title3.weight(.semibold)]
            styled.font = fonts[parsed.headingLevel - 1]
        }
        // An empty Text would collapse: a blank line keeps its height.
        if styled.characters.isEmpty {
            styled = AttributedString(" ")
        }
        return Rendered(styled: styled, isHeading: parsed.headingLevel > 0)
    }

    static func plain(line: String) -> String {
        String(parse(line: line).styled.characters)
    }

    private struct Parsed {
        var styled: AttributedString
        var headingLevel: Int
    }

    /// A line the inline parser rejects renders raw: the one `try?` kept by design.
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
