// Unit tests for the Markdown decisions: the iPhone toolbar's six
// transformations (`Markdown.apply`), each rule and the eleven-step trace the
// UI test drives, the preview's line (`Markdown.render`) and the list row's
// plain reading of it (`Markdown.plain`). Values alone — no text view, no
// model, no app launch.
import Foundation
import SwiftUI
import Testing

@testable import Notes_iOS

@Suite
struct MarkdownTests {
    private typealias Tool = Markdown.Tool

    private func apply(_ tool: Tool, _ text: String, caret: Int) -> Markdown.Edited {
        Markdown.apply(tool, text: text, selection: NSRange(location: caret, length: 0))
    }

    private func apply(_ tool: Tool, _ text: String, selecting range: NSRange) -> Markdown.Edited {
        Markdown.apply(tool, text: text, selection: range)
    }

    /// What a text view does to a keystroke: the typed text replaces the
    /// selection, and the caret lands after it.
    private func typing(_ typed: String, into edited: Markdown.Edited) -> Markdown.Edited {
        let text = edited.text as NSString
        return Markdown.Edited(
            text: text.replacingCharacters(in: edited.selection, with: typed),
            selection: NSRange(location: edited.selection.location + (typed as NSString).length, length: 0))
    }

    private func caret(_ edited: Markdown.Edited) -> Int {
        edited.selection.location
    }

    // MARK: wrapping

    @Test func boldWrapsASelectionAndKeepsItOnTheInnerText() {
        let edited = apply(.bold, "hello world", selecting: NSRange(location: 6, length: 5))
        #expect(edited.text == "hello **world**")
        #expect(edited.selection == NSRange(location: 8, length: 5))
    }

    @Test func italicAndCodeWrapASelectionTheSameWay() {
        let whole = NSRange(location: 0, length: 2)
        #expect(apply(.italic, "hi", selecting: whole).text == "*hi*")
        #expect(apply(.code, "hi", selecting: whole).text == "`hi`")
    }

    @Test func withNothingSelectedTheMarkersLandAtTheCaretAndTheCaretSitsBetween() {
        for (tool, markers) in [(Tool.bold, "**"), (.italic, "*"), (.code, "`")] {
            let edited = apply(tool, "ab", caret: 1)
            #expect(edited.text == "a" + markers + markers + "b", "\(tool)")
            #expect(edited.selection == NSRange(location: 1 + (markers as NSString).length, length: 0), "\(tool)")
        }
    }

    // MARK: link

    @Test func aLinkWithNothingSelectedLandsWithTextLabelled() {
        let edited = apply(.link, "see ", caret: 4)
        #expect(edited.text == "see [text](url)")
        #expect(edited.selection == NSRange(location: 5, length: 4))
    }

    @Test func aLinkOverASelectionMovesTheSelectionOntoTheURL() {
        let edited = apply(.link, "see example.com now", selecting: NSRange(location: 4, length: 11))
        #expect(edited.text == "see [example.com](url) now")
        #expect(edited.selection == NSRange(location: 17, length: 3))
    }

    // MARK: list

    @Test func aListPrefixesTheCaretsLineAndShiftsTheSelection() {
        let edited = apply(.list, "one\ntwo", selecting: NSRange(location: 5, length: 2))
        #expect(edited.text == "one\n- two")
        #expect(edited.selection == NSRange(location: 7, length: 2))
    }

    @Test func aSecondListPressInsertsASecondPrefix() {
        let first = apply(.list, "one", caret: 0)
        #expect(apply(.list, first.text, caret: caret(first)).text == "- - one")
    }

    // MARK: heading

    @Test func aPlainLineGainsOneHeadingLevel() {
        let edited = apply(.heading, "ab\ncd", caret: 4)
        #expect(edited.text == "ab\n### cd")
        #expect(edited.selection == NSRange(location: 8, length: 0))
    }

    @Test func aHeadingLineLosesItsMarker() {
        let edited = apply(.heading, "### cd", caret: 6)
        #expect(edited.text == "cd")
        #expect(edited.selection == NSRange(location: 2, length: 0))
    }

    @Test func anyOtherMarkerCountNormalizesToThree() {
        for line in ["# cd", "## cd", "#### cd", "##### cd"] {
            let edited = apply(.heading, line, caret: (line as NSString).length)
            #expect(edited.text == "### cd", "\(line)")
            #expect(edited.selection == NSRange(location: 6, length: 0), "\(line)")
        }
    }

    @Test func aHashNotFollowedByASpaceIsNoMarker() {
        #expect(apply(.heading, "#tag", caret: 4).text == "### #tag")
    }

    @Test func theHeadingActsOnTheLineTheSelectionStartsOnAndKeepsItsLength() {
        let edited = apply(.heading, "one\ntwo", selecting: NSRange(location: 5, length: 3))
        #expect(edited.text == "one\n### two")
        #expect(edited.selection == NSRange(location: 9, length: 3))
    }

    @Test func theCaretNeverLandsBeforeTheLinesStart() {
        // The caret sits just after the marker being removed: it lands on the
        // line's start, not in the line above.
        let edited = apply(.heading, "### x", caret: 3)
        #expect(edited.text == "x")
        #expect(edited.selection == NSRange(location: 0, length: 0))
    }

    // MARK: the trace the UI test drives

    @Test func theElevenStepTraceHoldsItsTextAndCarets() {
        var edited = Markdown.Edited(text: "", selection: NSRange(location: 0, length: 0))
        edited = apply(.bold, edited.text, caret: caret(edited))
        #expect(edited.text == "****", "1. Bold on a new note")
        #expect(edited.selection == NSRange(location: 2, length: 0))
        edited = typing("hi", into: edited)
        #expect(edited.text == "**hi**", "2. Type hi")
        edited = typing("\n", into: edited)
        #expect(edited.text == "**hi\n**", "3. Type a newline")
        edited = apply(.italic, edited.text, caret: caret(edited))
        #expect(edited.text == "**hi\n****", "4. Italic")
        #expect(edited.selection == NSRange(location: 6, length: 0))
        edited = typing("yo", into: edited)
        #expect(edited.text == "**hi\n*yo***", "5. Type yo")
        edited = apply(.heading, edited.text, caret: caret(edited))
        #expect(edited.text == "**hi\n### *yo***", "6. Heading on")
        #expect(edited.selection == NSRange(location: 12, length: 0))
        edited = apply(.heading, edited.text, caret: caret(edited))
        #expect(edited.text == "**hi\n*yo***", "7. Heading off")
        edited = apply(.heading, edited.text, caret: caret(edited))
        #expect(edited.text == "**hi\n### *yo***", "8. Heading on again")
        edited = apply(.link, edited.text, caret: caret(edited))
        #expect(edited.text == "**hi\n### *yo[text](url)***", "9. Link")
        #expect(edited.selection == NSRange(location: 13, length: 4), "9. text selected")
        edited = typing("example.com", into: edited)
        #expect(edited.text == "**hi\n### *yo[example.com](url)***", "10. Type example.com")
        #expect(edited.selection == NSRange(location: 24, length: 0), "10. the caret before ](url)")
        edited = apply(.list, edited.text, caret: caret(edited))
        #expect(edited.text == "**hi\n- ### *yo[example.com](url)***", "11. List")
        #expect(edited.selection == NSRange(location: 26, length: 0), "11. the caret moved with the line")
    }

    // MARK: the preview's line

    @Test func aHeadingRendersWithoutItsMarkersAtItsLevelsSize() {
        let (one, two, three) = (
            Markdown.render(line: "# One"), Markdown.render(line: "## Two"), Markdown.render(line: "### Three")
        )
        #expect(String(one.styled.characters) == "One")
        #expect(String(two.styled.characters) == "Two")
        #expect(String(three.styled.characters) == "Three")
        #expect(one.isHeading && two.isHeading && three.isHeading)
        #expect(one.styled.font == .title.weight(.bold))
        #expect(two.styled.font == .title2.weight(.bold))
        #expect(three.styled.font == .title3.weight(.semibold))
    }

    @Test func inlineSyntaxRendersStyledAndListsStayLiteral() {
        let bold = Markdown.render(line: "**bold** move")
        #expect(String(bold.styled.characters) == "bold move")
        #expect(!bold.isHeading)
        let literal = Markdown.render(line: "- plain item")
        #expect(String(literal.styled.characters) == "- plain item")
        #expect(!literal.isHeading)
        #expect(String(Markdown.render(line: "```swift").styled.characters) == "```swift")
        #expect(Markdown.render(line: "#### four").isHeading == false)
    }

    @Test func aBlankLineKeepsItsHeight() {
        let blank = Markdown.render(line: "")
        #expect(String(blank.styled.characters) == " ")
    }

    // MARK: the list row's line

    @Test func plainReadsAHeadingWithoutItsMarkers() {
        #expect(Markdown.plain(line: "# One") == "One")
        #expect(Markdown.plain(line: "### **Bold** title") == "Bold title")
    }

    @Test func plainDropsTheInlineMarkers() {
        #expect(Markdown.plain(line: "**bold** move") == "bold move")
        #expect(Markdown.plain(line: "*italic* move") == "italic move")
        #expect(Markdown.plain(line: "`code` move") == "code move")
    }

    @Test func plainKeepsALinksText() {
        #expect(Markdown.plain(line: "see [example.com](https://example.com) now") == "see example.com now")
    }

    /// The preview pads a blank line to keep its height; a row's line has
    /// the row's padding and reads empty, so a blank stays no line.
    @Test func aLineThatReadsBlankIsTheEmptyString() {
        #expect(Markdown.plain(line: "") == "")
        #expect(Markdown.plain(line: "# ") == "")
    }

    /// What the parser does not know stays the source, as in the preview:
    /// the row never claims a rendering the preview would not show.
    @Test func plainLeavesWhatTheParserDoesNotKnowAsWritten() {
        #expect(Markdown.plain(line: "- plain item") == "- plain item")
        #expect(Markdown.plain(line: "#### four") == "#### four")
        #expect(Markdown.plain(line: "#tag") == "#tag")
        #expect(Markdown.render(line: "#tag").isHeading == false)
    }
}
