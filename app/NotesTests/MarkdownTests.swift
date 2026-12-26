import Foundation
import SwiftUI
import Testing
import UIKit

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

  /// What an editor holds: a text and its selection, written as one line with the selection in ⟦ ⟧ and a caret as ‸.
  private struct Shown: Equatable, CustomStringConvertible {
    var text: String
    var selection: NSRange

    init(text: String, selection: NSRange) {
      (self.text, self.selection) = (text, selection)
    }

    init(_ line: String) {
      let start = (line as NSString).rangeOfCharacter(from: ["⟦", "‸"]).location
      let end = (line as NSString).range(of: "⟧").location
      text = line.filter { !"⟦⟧‸".contains($0) }
      selection = NSRange(location: start, length: end == NSNotFound ? 0 : end - start - 1)
    }

    var description: String {
      let text = text as NSString
      let selected = text.substring(with: selection)
      return text.replacingCharacters(
        in: selection, with: selected.isEmpty ? "‸" : "⟦\(selected)⟧")
    }

    /// As the editor does it: the part that the press changes is replaced, and the selection set.
    func pressing(_ tool: Tool) -> Shown {
      let edited = Markdown.apply(tool, text: text, selection: selection)
      return Shown(
        text: (text as NSString).replacingCharacters(
          in: edited.replaced, with: edited.replacement),
        selection: edited.selection)
    }

    func typing(_ typed: String) -> Shown {
      Shown(
        text: (text as NSString).replacingCharacters(in: selection, with: typed),
        selection: NSRange(
          location: selection.location + (typed as NSString).length, length: 0))
    }
  }

  private func caret(_ edited: Markdown.Edited) -> Int {
    edited.selection.location
  }

  /// What ends a line, for the buttons and for the Preview alike: each of these is one end, "\r\n" too.
  private static let lineEnds = [
    "\n", "\r\n", "\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}",
  ]

  @Test(arguments: lineEnds)
  func theButtonsAndThePreviewPartLinesAlikeAtEachLineEnd(end: String) {
    let parted = ["# one", "two", "", "three"]
    let text = parted.joined(separator: end)
    #expect(Markdown.lines(of: text) == parted)

    let nsText = text as NSString
    var start = 0
    for (index, line) in parted.enumerated() {
      let range = NSRange(location: start, length: (line as NSString).length)
      let next = range.upperBound + (index == parted.count - 1 ? 1 : (end as NSString).length)
      // Every place of the line and of its end, between the two of "\r\n" too
      for place in start..<next {
        #expect(Markdown.line(of: nsText, at: place) == range, "at \(place)")
      }
      start = next
    }
  }

  @Test(arguments: lineEnds)
  func theLineButtonsMarkEachLineAtEachLineEnd(end: String) {
    let text = ["one", "two", "three"].joined(separator: end)
    let listed = Markdown.apply(
      .list, text: text, selection: NSRange(location: 0, length: (text as NSString).length))
    #expect(listed.text == ["- one", "- two", "- three"].joined(separator: end))
    let second = (("one" + end) as NSString).length
    #expect(
      apply(.heading, text, caret: second + 1).text
        == ["one", "### two", "three"].joined(separator: end))
    let linked = ["one", "two [x](url) three", "four"].joined(separator: end)
    #expect(
      apply(.link, linked, caret: second + 5).text
        == ["one", "two x three", "four"].joined(separator: end))
  }

  @Test(arguments: lineEnds)
  func aHeadingsLineEndsAtEachLineEndInThePreview(end: String) {
    let rendered = Markdown.lines(of: "# title\(end)body").map { Markdown.render(line: $0) }
    #expect(rendered.map(\.isHeading) == [true, false])
  }

  @Test @MainActor func thePreviewMakesItsLinesOnceForEachText() async throws {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
      "the app the unit tests run in has no window scene")
    let window = UIWindow(windowScene: scene)
    defer { window.isHidden = true }
    var made = 0
    let blank = Markdown.render(line: "")
    let note = (1...1000).map { "line \($0)" }.joined(separator: "\n")
    let preview = MarkdownPreview(text: note) { _ in
      made += 1
      return blank
    }
    let host = UIHostingController(rootView: preview)
    window.rootViewController = host
    window.makeKeyAndVisible()
    window.layoutIfNeeded()
    try await waitUntil("the preview's lines") { made >= 1000 }
    host.view.layoutIfNeeded()
    await Task.yield()
    #expect(made == 1000, "the note was read anew for its lines")

    host.rootView = MarkdownPreview(text: note + "\nlast", render: preview.render)
    try await waitUntil("the lines of the next text") {
      host.view.layoutIfNeeded()
      return made >= 2001
    }
    #expect(made == 2001)
  }

  @Test func boldWrapsASelectionAndKeepsItOnTheInnerText() {
    let edited = apply(.bold, "hello world", selecting: NSRange(location: 6, length: 5))
    #expect(edited.text == "hello **world**")
    #expect(edited.selection == NSRange(location: 8, length: 5))
  }

  @Test func aLineStartingWithASpaceIsNoHeading() {
    #expect(!Markdown.render(line: " indented").isHeading)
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
      #expect(
        edited.selection == NSRange(location: 1 + (markers as NSString).length, length: 0),
        "\(tool)")
    }
  }

  @Test func aLinkWithNothingSelectedLandsWithTextLabelled() {
    let edited = apply(.link, "see ", caret: 4)
    #expect(edited.text == "see [text](url)")
    #expect(edited.selection == NSRange(location: 5, length: 4))
  }

  @Test func aLinkOverASelectionMovesTheSelectionOntoTheURL() {
    let edited = apply(.link, "see example.com now", selecting: NSRange(location: 4, length: 11))
    #expect(edited.text == "see [example.com](url) now")
    #expect(edited.selection == NSRange(location: 18, length: 3), "not on the letters url")
  }

  @Test func aListPrefixesTheCaretsLineAndShiftsTheSelection() {
    let edited = apply(.list, "one\ntwo", selecting: NSRange(location: 5, length: 2))
    #expect(edited.text == "one\n- two")
    #expect(edited.selection == NSRange(location: 7, length: 2))
  }

  /// Each button over each kind of selection: what stands before, after a press, and after a second one.
  @Test(arguments: [
    (Tool.bold, "a‸ b", "a**‸** b", "a‸ b"), (.bold, "one ⟦two⟧", "one **⟦two⟧**", "one ⟦two⟧"),
    (.bold, "a\n⟦one two⟧\nb", "a\n**⟦one two⟧**\nb", "a\n⟦one two⟧\nb"),
    (.bold, "⟦one\ntwo⟧\nb", "**⟦one\ntwo⟧**\nb", "⟦one\ntwo⟧\nb"),
    (.bold, "end‸", "end**‸**", "end‸"),
    (.italic, "a‸ b", "a*‸* b", "a‸ b"), (.italic, "one ⟦two⟧", "one *⟦two⟧*", "one ⟦two⟧"),
    (.italic, "a\n⟦one two⟧\nb", "a\n*⟦one two⟧*\nb", "a\n⟦one two⟧\nb"),
    (.italic, "⟦one\ntwo⟧\nb", "*⟦one\ntwo⟧*\nb", "⟦one\ntwo⟧\nb"),
    (.italic, "end‸", "end*‸*", "end‸"),
    (.code, "a‸ b", "a`‸` b", "a‸ b"), (.code, "one ⟦two⟧", "one `⟦two⟧`", "one ⟦two⟧"),
    (.code, "a\n⟦one two⟧\nb", "a\n`⟦one two⟧`\nb", "a\n⟦one two⟧\nb"),
    (.code, "⟦one\ntwo⟧\nb", "`⟦one\ntwo⟧`\nb", "⟦one\ntwo⟧\nb"), (.code, "end‸", "end`‸`", "end‸"),
    (.link, "a‸ b", "a[⟦text⟧](url) b", "a‸ b"),
    (.link, "one ⟦two⟧", "one [two](⟦url⟧)", "one two‸"),
    (.link, "a\n⟦one [1]⟧\nb", "a\n[one [1]](⟦url⟧)\nb", "a\none [1]‸\nb"),
    (.link, "⟦one\ntwo⟧\nb", "[one\ntwo](⟦url⟧)\nb", "one\ntwo‸\nb"),
    (.link, "end‸", "end[⟦text⟧](url)", "end‸"),
    (.heading, "a\none‸ two", "a\n### one‸ two", "a\none‸ two"),
    (.heading, "one ⟦two⟧", "### one ⟦two⟧", "one ⟦two⟧"),
    (.heading, "a\n⟦one two⟧\nb", "a\n### ⟦one two⟧\nb", "a\n⟦one two⟧\nb"),
    (.heading, "⟦one\ntwo⟧\nb", "### ⟦one\ntwo⟧\nb", "⟦one\ntwo⟧\nb"),
    (.heading, "a\n‸", "a\n### ‸", "a\n‸"),
    (.list, "a\none‸ two", "a\n- one‸ two", "a\none‸ two"),
    (.list, "one ⟦two⟧", "- one ⟦two⟧", "one ⟦two⟧"),
    (.list, "a\n⟦one two⟧\nb", "a\n- ⟦one two⟧\nb", "a\n⟦one two⟧\nb"),
    (.list, "⟦one\ntwo⟧\nb", "- ⟦one\n- two⟧\nb", "⟦one\ntwo⟧\nb"),
    (.list, "⟦one\ntwo\n⟧b", "- ⟦one\n- two\n⟧b", "⟦one\ntwo\n⟧b"),
    (.list, "a\n‸", "a\n- ‸", "a\n‸"),
  ])
  private func aPressKeepsWhatWasSelectedAndASecondOneTakesItsMarksAway(
    tool: Tool, before: String, once: String, twice: String
  ) {
    let first = Shown(before).pressing(tool)
    #expect(first.description == once)
    #expect(first.pressing(tool).description == twice)
  }

  /// The first press writes its marks beside those that are there, and the second gives the text back.
  @Test(arguments: [
    // One can both open and close, and the other opens another pair
    (Tool.italic, "5*3 = 15, ⟦so⟧ *this*", "5*3 = 15, *⟦so⟧* *this*"),
    (.italic, "5*3 = 15, so‸ *this*", "5*3 = 15, so*‸* *this*"),
    (.bold, "2**8 = 256, ⟦so⟧ **big**", "2**8 = 256, **⟦so⟧** **big**"),
    (.bold, "2**8 = 256, so‸ **big**", "2**8 = 256, so**‸** **big**"),
    (.italic, "⟦2*3⟧ and *c*", "*⟦2*3⟧* and *c*"),
    (.italic, "5*3, ⟦so 😀 e\u{301}⟧ *this*", "5*3, *⟦so 😀 e\u{301}⟧* *this*"),
    // Both can do both, or one of them can
    (.italic, "5*3 = 15, ⟦so⟧ 4*5", "5*3 = 15, *⟦so⟧* 4*5"),
    (.italic, "a*b ⟦c⟧ d*", "a*b *⟦c⟧* d*"), (.italic, "*a ⟦b⟧ 5*3", "*a *⟦b⟧* 5*3"),
    (.italic, "(a+b)*c ⟦and⟧ d*(e+f)", "(a+b)*c *⟦and⟧* d*(e+f)"),
    (.italic, "*a ⟦b⟧ 5*.3", "*a *⟦b⟧* 5*.3"),
    (.code, "a`b ⟦c⟧ d`e", "a`b `⟦c⟧` d`e"),
    // One that can do both stands between the two
    (.italic, "*a 5*3 ⟦b⟧ c*", "*a 5*3 *⟦b⟧* c*"),
    // The caret is beside a character that was typed
    (.italic, "5*‸3", "5**‸*3"), (.bold, "5*‸3", "5***‸**3"), (.italic, "2**‸8", "2***‸*8"),
    (.italic, "*note: 5 ‸* 3", "*note: 5 *‸** 3"),
  ])
  private func aPressTakesNoCharacterThatWasTypedAndASecondOneGivesTheTextBack(
    tool: Tool, before: String, once: String
  ) {
    let first = Shown(before).pressing(tool)
    #expect(first.description == once)
    #expect(first.pressing(tool).description == before)
  }

  @Test(arguments: [
    // The selection holds the marks, or one of them
    (Tool.bold, "a ⟦**b**⟧", "a ⟦b⟧"), (.bold, "⟦**b⟧**", "⟦b⟧"), (.code, "⟦`b`⟧", "⟦b⟧"),
    // It is a part of what is marked
    (.bold, "**one‸ two**", "one‸ two"), (.italic, "*one ⟦two⟧*", "one ⟦two⟧"),
    (.bold, "**hi‸**", "hi‸"), (.bold, "a **hi ‸**", "a hi ‸"),
    (.italic, "5*3 (*one‸ two*).", "5*3 (one‸ two)."),
    (.italic, "*one‸ two*, 5*3", "one‸ two, 5*3"),
    (.bold, "（**一‸ 二**）。", "（一‸ 二）。"),
    // The other mark of the same character stays
    (.italic, "**⟦a⟧**", "***⟦a⟧***"), (.italic, "***⟦a⟧***", "**⟦a⟧**"),
    (.bold, "***⟦a⟧***", "*⟦a⟧*"),
    (.bold, "*⟦a⟧*", "***⟦a⟧***"),
    // A part of the selection is marked: all of it is
    (.bold, "⟦**a** b⟧", "**⟦a b⟧**"), (.bold, "**a ⟦b** c⟧", "**a ⟦b c⟧**"),
    (.bold, "⟦a **b⟧ c**", "**⟦a b⟧ c**"), (.bold, "**a ⟦b** c **d⟧ e**", "**a ⟦b c d⟧ e**"),
    (.italic, "⟦2*3 and *c*⟧", "*⟦2*3 and c⟧*"),
    // Characters that mark nothing
    (.italic, "⟦2 * 3 * 4⟧", "*⟦2 * 3 * 4⟧*"), (.italic, "* on‸e", "* on*‸*e"),
    (.link, "[⟦site⟧](a.b/c_(d))", "⟦site⟧ a.b/c_(d)"), (.link, "⟦[site](url)⟧", "⟦site⟧"),
    (.link, "[x](url) an‸d", "[x](url) an[⟦text⟧](url)d"),
    // A caret beside a link is in none
    (.link, "[x](a.b)‸", "[x](a.b)[⟦text⟧](url)"), (.link, "‸[x](a.b)", "[⟦text⟧](url)[x](a.b)"),
    (.link, "[x](a.b‸)", "x a.b‸"), (.link, "[‸x](a.b)", "‸x a.b"),
    (.heading, "⟦### Title⟧", "⟦Title⟧"), (.heading, "##‸# Title", "‸Title"),
    (.heading, "- ### on‸e", "- on‸e"), (.list, "### - on‸e", "### on‸e"),
    (.list, "⟦- one\ntwo\n  - three⟧", "⟦- one\n- two\n  - three⟧"),
    (.list, "  on‸e", "  - on‸e"),
  ])
  private func aPressReadsTheMarksThatStandThereAlready(tool: Tool, before: String, after: String) {
    #expect(Shown(before).pressing(tool).description == after)
  }

  /// Italic and bold share the star, and a press of Italic leaves the pair of bold whole.
  @Test(arguments: [
    // Italic's pair holds more than bold's, so one run has both marks and the other bold's alone
    ("***⟦one⟧** two*", "**⟦one⟧** two"), ("*one **⟦two⟧***", "one **⟦two⟧**"),
    ("***on‸e** two*", "**on‸e** two"), ("⟦***one**⟧ two*", "⟦**one**⟧ two"),
    ("**⟦*one⟧** two*", "**⟦one⟧** two"), ("***one** ⟦two⟧*", "**one** ⟦two⟧"),
    // Bold's pair holds more than italic's
    ("***⟦one⟧* two**", "**⟦one⟧ two**"), ("**one *⟦two⟧***", "**one ⟦two⟧**"),
  ])
  private func italicTakesItsOwnPairAwayAndLeavesBolds(before: String, after: String) {
    #expect(Shown(before).pressing(.italic).description == after)
  }

  /// The star beside the selection is not one of a pair for certain, and to take it would take one of bold's with it.
  @Test(arguments: [
    ("***⟦one⟧** 5*3", "****⟦one⟧*** 5*3"), ("2***⟦x⟧**3", "2****⟦x⟧***3"),
    ("a **⟦b⟧* c**", "a ***⟦b⟧** c**"), ("**a**⟦b⟧*c", "**a***⟦b⟧**c"),
  ])
  private func italicBreaksNoPairOfBoldAndASecondPressGivesTheTextBack(
    before: String, once: String
  ) {
    let first = Shown(before).pressing(.italic)
    #expect(first.description == once)
    #expect(first.pressing(.italic).description == before)
  }

  /// As many backticks as open a span of code close it, and any other number between them is its text.
  @Test(arguments: [
    ("``⟦a⟧``", "⟦a⟧"), ("``on‸e two``", "on‸e two"), ("⟦``a``⟧", "⟦a⟧"), ("⟦``a⟧``", "⟦a⟧"),
    ("```⟦a⟧```", "⟦a⟧"), ("``⟦a`b⟧``", "⟦a`b⟧"), ("⟦``a`b``⟧", "⟦a`b⟧"),
    ("``a`b ⟦c⟧``", "a`b ⟦c⟧"), ("``⟦a⟧ `b``", "⟦a⟧ `b"), ("``a `⟦b⟧` c``", "a `⟦b⟧` c"),
    // A part of the selection is marked: the longest mark stands round it all, as a shorter one can be in the text
    ("⟦``a`c`` b⟧", "``⟦a`c b⟧``"), ("``a ⟦b`` c⟧", "``a ⟦b c⟧``"),
    ("⟦a ``b⟧ c``", "``⟦a b⟧ c``"), ("`a ⟦b` ``c`d``⟧", "``a ⟦b c`d⟧``"),
    ("⟦``c`d`` `a⟧ b`", "``⟦c`d a⟧ b``"),
  ])
  private func codeReadsAMarkOfAnyLengthAsOne(before: String, after: String) {
    #expect(Shown(before).pressing(.code).description == after)
  }

  @Test(arguments: [
    ("a`‸b", "a``‸`b"), ("``a‸``a``", "``a`‸```a``"),
    ("a‸`b", "a`‸``b"), ("5`⟦x⟧ 3", "5``⟦x⟧` 3"), ("5``⟦x⟧ 3", "5```⟦x⟧` 3"),
    ("``⟦a⟧ b", "```⟦a⟧` b"), ("`a`⟦b⟧``c``", "`a``⟦b⟧```c``"), ("⟦``a` b⟧", "`⟦``a` b⟧`"),
    // Its text begins with a backtick, or two typed ones stand there and a press wrote the rest: the text is the same
    ("``⟦a⟧` b``", "```⟦a⟧`` b``"), ("`x ``⟦y⟧` z", "`x ```⟦y⟧`` z"),
  ])
  private func codeTakesNoBacktickOfAnotherLengthAndASecondPressGivesTheTextBack(
    before: String, once: String
  ) {
    let first = Shown(before).pressing(.code)
    #expect(first.description == once)
    #expect(first.pressing(.code).description == before)
  }

  /// After the first press the text reads in two ways, and no press takes what may have been typed.
  @Test(arguments: [
    (Tool.code, "``a``⟦b⟧c``", "``a```⟦b⟧`c``", "``a````⟦b⟧``c``"),
    (.italic, "**5⟦b⟧*", "**5*⟦b⟧**", "**5**⟦b⟧***"),
  ])
  private func aSecondPressInDoubtWritesMoreAndTakesNothingThatWasTyped(
    tool: Tool, before: String, once: String, twice: String
  ) {
    let first = Shown(before).pressing(tool)
    #expect(first.description == once)
    #expect(first.pressing(tool).description == twice)
  }

  /// A bracket of another paragraph is no part of the link: it was typed for itself.
  @Test(arguments: [
    ("a [ b\n\nx](⟦a.b⟧)", "a [ b\n\nx]([a.b](⟦url⟧))"),
    ("a [ b\n \t\nx](⟦a.b⟧)", "a [ b\n \t\nx]([a.b](⟦url⟧))"),
    ("⟦x⟧](a.b\n\nc) d", "[x](⟦url⟧)](a.b\n\nc) d"),
    ("[⟦x⟧](a.b\n\nc) d", "[[x](⟦url⟧)](a.b\n\nc) d"),
    // The next line's own mark begins another paragraph, and a heading is one line
    ("- a [ b\n- x](⟦a.b⟧)", "- a [ b\n- x]([a.b](⟦url⟧))"),
    ("a [ b\n### x](⟦a.b⟧)", "a [ b\n### x]([a.b](⟦url⟧))"),
    ("### a [ b\nx](⟦a.b⟧)", "### a [ b\nx]([a.b](⟦url⟧))"),
    ("[⟦x⟧](a.b\n- c) d", "[[x](⟦url⟧)](a.b\n- c) d"),
    // A press wrote it over two paragraphs, and it is no link
    ("[one\n\ntwo](⟦url⟧)", "[one\n\ntwo]([url](⟦url⟧))"),
    // A line's end alone begins none
    ("[one\ntwo](⟦a.b⟧)", "one\ntwo ⟦a.b⟧"), ("- [one\n  two](⟦a.b⟧)", "- one\n  two ⟦a.b⟧"),
    ("a [ b\n\n[⟦x⟧](a.b)", "a [ b\n\n⟦x⟧ a.b"),
  ])
  private func aLinksMarksAreOfOneParagraph(before: String, after: String) {
    #expect(Shown(before).pressing(.link).description == after)
  }

  /// Each finds its mark behind the other's. So a second press of each, in whatever order, gives the line back, and a list's
  /// row keeps its depth.
  @Test(arguments: ["  - on‸e", "\t- ⟦one⟧", "- on‸e", "  on‸e", "\ton‸e", "on‸e"])
  func headingAndListPressedTwiceInAnyOrderGiveTheLineBack(before: String) {
    for order in [
      [Tool.heading, .list, .list, .heading], [.list, .heading, .heading, .list],
      [.heading, .list, .heading, .list], [.list, .heading, .list, .heading],
    ] {
      let after = order.reduce(Shown(before)) { $0.pressing($1) }
      #expect(after.description == before, "\(order)")
    }
  }

  /// A heading's mark makes one at the line's start alone, so it goes in front of the indentation, and a list's behind it.
  @Test(arguments: [
    ("  - on‸e", "###   - on‸e", "###   on‸e", "  on‸e"),
    ("\t- ⟦one⟧", "### \t- ⟦one⟧", "### \t⟦one⟧", "\t⟦one⟧"),
    ("- on‸e", "### - on‸e", "### on‸e", "on‸e"),
    ("  on‸e", "###   on‸e", "###   - on‸e", "  - on‸e"),
  ])
  func onAnIndentedLineHeadingAndListEachFindTheOthersMark(
    before: String, heading: String, thenList: String, thenHeading: String
  ) {
    let first = Shown(before).pressing(.heading)
    #expect(first.description == heading)
    #expect(Markdown.render(line: first.text).isHeading)
    #expect(first.pressing(.heading).description == before)
    let second = first.pressing(.list)
    #expect(second.description == thenList)
    #expect(second.pressing(.heading).description == thenHeading)
  }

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
    let edited = apply(.heading, "### x", caret: 3)
    #expect(edited.text == "x")
    #expect(edited.selection == NSRange(location: 0, length: 0))
  }

  @Test func aNoteWrittenWithTheButtonsHoldsItsTextAndCarets() {
    var shown = Shown("‸")
    for (step, after) in [
      (Step.press(.bold), "**‸**"), (.type("hi"), "**hi‸**"), (.type("\n"), "**hi\n‸**"),
      (.press(.italic), "**hi\n*‸***"), (.type("yo"), "**hi\n*yo‸***"),
      (.press(.heading), "**hi\n### *yo‸***"), (.press(.heading), "**hi\n*yo‸***"),
      (.press(.heading), "**hi\n### *yo‸***"), (.press(.link), "**hi\n### *yo[⟦text⟧](url)***"),
      (.type("example.com"), "**hi\n### *yo[example.com‸](url)***"),
      (.press(.list), "**hi\n- ### *yo[example.com‸](url)***"),
      (.press(.code), "**hi\n- ### *yo[example.com`‸`](url)***"),
    ] {
      switch step {
      case .press(let tool): shown = shown.pressing(tool)
      case .type(let typed): shown = shown.typing(typed)
      }
      #expect(shown.description == after, "\(step)")
    }
  }

  private enum Step {
    case press(Tool)
    case type(String)
  }

  @Test func aHeadingRendersWithoutItsMarkersAtItsLevelsSize() {
    let (one, two, three) = (
      Markdown.render(line: "# One"), Markdown.render(line: "## Two"),
      Markdown.render(line: "### Three")
    )
    #expect(String(one.styled.characters) == "One")
    #expect(String(two.styled.characters) == "Two")
    #expect(String(three.styled.characters) == "Three")
    #expect(one.isHeading)
    #expect(two.isHeading)
    #expect(three.isHeading)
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

  @Test func aHashNotFollowedByASpaceRendersAsNoHeading() {
    #expect(Markdown.render(line: "#tag").isHeading == false)
  }

  #if os(iOS)
    @MainActor
    @Test func theKeyboardBarsButtonsTakeTheLabelColourNotTheAccent() {
      let bar = MarkdownBar.make { _ in }
      let buttons = bar.subviews.flatMap(\.subviews).compactMap { $0 as? UIButton }
      #expect(buttons.count == 6)
      for button in buttons {
        #expect(button.tintColor == .label)
      }
    }
  #endif
}
