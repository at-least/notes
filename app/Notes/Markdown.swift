import Foundation
import NotesSync
import SwiftUI

enum Markdown {
  enum Tool: CaseIterable {
    case heading, bold, italic, code, link, list
  }

  struct Edited: Equatable {
    let text: String
    let selection: NSRange
    /// The one part of the text before that holds every change, and what stands in its place.
    let replaced: NSRange
    let replacement: String
  }

  /// Marks what is selected, or takes the marks away where the tool's are on all of it already. What was selected stays
  /// selected, without the marks; a link's address is selected instead, as it is typed next.
  static func apply(_ tool: Tool, text: String, selection: NSRange) -> Edited {
    let nsText = text as NSString
    let changes =
      switch tool {
      case .bold: InlineMark.bold.changes(in: nsText, over: selection)
      case .italic: InlineMark.italic.changes(in: nsText, over: selection)
      case .code: InlineMark.code.changes(in: nsText, over: selection)
      case .list: listChanges(in: nsText, over: selection)
      case .heading: [headingChange(in: nsText, over: selection)]
      case .link: linkChanges(in: nsText, over: selection)
      }
    let edited = applying(changes, to: nsText, selection: selection)
    if edited.text == text {
      // The selection held one of the two marks round it: all that is left in it is marked
      return apply(tool, text: text, selection: edited.selection)
    }
    if tool == .link, let first = changes.first, !first.text.isEmpty {
      return selectingWhatIsTypedNext(
        ofTheLinkIn: edited, wasAnythingSelected: selection.length > 0)
    }
    return edited
  }

  /// One place of a text that a press changes.
  fileprivate struct Change {
    var range: NSRange
    var text = ""
    /// A closing mark goes in behind the end of the selection and moves none of it.
    var closes = false
  }

  /// `changes` stand in the text's order.
  private static func applying(_ changes: [Change], to text: NSString, selection: NSRange) -> Edited
  {
    let edited = NSMutableString(string: text)
    for change in changes.reversed() {
      edited.replaceCharacters(in: change.range, with: change.text)
    }
    func moved(_ place: Int) -> Int {
      changes.reduce(place) { moved, change in
        guard !change.closes, change.range.location <= place else { return moved }
        let taken = min(change.range.upperBound, place) - change.range.location
        // Inside of what is taken away there is no place left but its start
        let isBehind = change.range.upperBound <= place
        return moved - taken + (isBehind ? (change.text as NSString).length : 0)
      }
    }
    let start = moved(selection.location)
    let from = changes.first?.range.location ?? 0
    let replaced = NSRange(
      location: from, length: (changes.last?.range.upperBound ?? from) - from)
    return Edited(
      text: edited as String,
      selection: NSRange(location: start, length: moved(selection.upperBound) - start),
      replaced: replaced,
      replacement: edited.substring(
        with: NSRange(
          location: from, length: replaced.length + edited.length - text.length)))
  }

  // MARK: The marks at a line's start

  private static let listMarker = "- "
  private static let headingMarker = "### "

  /// Every line that the selection touches is marked, or, where all are, none.
  private static func listChanges(in text: NSString, over selection: NSRange) -> [Change] {
    let lines = lines(of: text, touchedBy: selection)
    let markers = lines.map { lineMarkers(of: text, line: $0).list }
    if markers.allSatisfy({ $0 != nil }) {
      return markers.compactMap { $0.map { Change(range: $0) } }
    }
    return zip(lines, markers).filter { $1 == nil }.map { line, _ in
      Change(
        range: NSRange(location: endOfIndentation(of: text, line: line), length: 0),
        text: listMarker)
    }
  }

  /// The line that the selection starts on is a heading of the one level that the button makes, or none.
  private static func headingChange(in text: NSString, over selection: NSRange) -> Change {
    let line = lines(of: text, touchedBy: selection)[0]
    guard let marker = lineMarkers(of: text, line: line).heading else {
      return Change(range: NSRange(location: line.location, length: 0), text: headingMarker)
    }
    return Change(
      range: marker, text: text.substring(with: marker) == headingMarker ? "" : headingMarker)
  }

  /// A line can have both, in either order: each button finds its own behind the other's.
  private static func lineMarkers(of text: NSString, line: NSRange) -> (
    list: NSRange?, heading: NSRange?
  ) {
    var markers: (list: NSRange?, heading: NSRange?)
    var at = endOfIndentation(of: text, line: line)
    while true {
      let rest = NSRange(location: at, length: line.upperBound - at)
      let list = text.range(of: "^- ", options: .regularExpression, range: rest)
      let heading = text.range(of: "^#+ ", options: .regularExpression, range: rest)
      if markers.list == nil, list.length > 0 {
        markers.list = list
        at = list.upperBound
      } else if markers.heading == nil, heading.length > 0 {
        markers.heading = heading
        at = heading.upperBound
      } else {
        return markers
      }
    }
  }

  private static func endOfIndentation(of text: NSString, line: NSRange) -> Int {
    text.range(of: "^[ \\t]*", options: .regularExpression, range: line).upperBound
  }

  /// The lines without their ends. One that a selection only ends before the first character of is not touched.
  private static func lines(of text: NSString, touchedBy selection: NSRange) -> [NSRange] {
    var lines = [line(of: text, at: selection.location)]
    while let last = lines.last, last.upperBound + 1 < selection.upperBound {
      lines.append(line(of: text, at: last.upperBound + 1))
    }
    return lines
  }

  fileprivate static func line(of text: NSString, at place: Int) -> NSRange {
    let before = text.range(
      of: "\n", options: .backwards, range: NSRange(location: 0, length: place))
    let start = before.location == NSNotFound ? 0 : before.upperBound
    let after = text.range(
      of: "\n", range: NSRange(location: place, length: text.length - place))
    let end = after.location == NSNotFound ? text.length : after.location
    return NSRange(location: start, length: end - start)
  }

  // MARK: The link

  private static let labelToType = "text"
  private static let addressToType = "url"

  private static func linkChanges(in text: NSString, over selection: NSRange) -> [Change] {
    guard let link = link(in: text, around: selection) else {
      let end = NSRange(location: selection.upperBound, length: 0)
      if selection.length == 0 {
        return [Change(range: end, text: "[\(labelToType)](\(addressToType))")]
      }
      return [
        Change(range: NSRange(location: selection.location, length: 0), text: "["),
        Change(range: end, text: "](\(addressToType))", closes: true),
      ]
    }
    let (label, address) = (text.substring(with: link.label), text.substring(with: link.address))
    let whole = NSRange(
      location: link.label.location - 1, length: link.address.upperBound + 2 - link.label.location)
    if label == labelToType, address == addressToType, selection == link.label {
      return [Change(range: whole)]
    }
    let opening = Change(range: NSRange(location: whole.location, length: 1))
    let isTyped = !address.isEmpty && address != addressToType
    if isTyped {
      // The address is the person's word like the label: a space parts the two, and the marks alone go
      return [
        opening,
        Change(
          range: NSRange(location: link.label.upperBound, length: 2), text: label.isEmpty ? "" : " "
        ),
        Change(range: NSRange(location: link.address.upperBound, length: 1)),
      ]
    }
    return [
      opening,
      Change(
        range: NSRange(
          location: link.label.upperBound, length: whole.upperBound - link.label.upperBound)),
    ]
  }

  private static func selectingWhatIsTypedNext(
    ofTheLinkIn edited: Edited, wasAnythingSelected: Bool
  ) -> Edited {
    let selection =
      wasAnythingSelected
      ? NSRange(
        location: edited.selection.upperBound + 2, length: (addressToType as NSString).length)
      : NSRange(
        location: edited.selection.location
          - ("\(labelToType)](\(addressToType))" as NSString).length,
        length: (labelToType as NSString).length)
    return Edited(
      text: edited.text, selection: selection, replaced: edited.replaced,
      replacement: edited.replacement)
  }

  /// The link that holds the whole selection, its marks included. Brackets inside the label and the address are theirs
  /// where they come in pairs.
  private static func link(in text: NSString, around selection: NSRange) -> (
    label: NSRange, address: NSRange
  )? {
    let last = line(of: text, at: selection.upperBound)
    var search = NSRange(
      location: line(of: text, at: selection.location).location, length: 0)
    search.length = last.upperBound - search.location
    while true {
      let middle = text.range(of: "](", range: search)
      guard middle.location != NSNotFound else { return nil }
      if let start = partner(of: "]", as: "[", in: text, from: middle.location - 1, by: -1),
        let end = partner(of: "(", as: ")", in: text, from: middle.upperBound, by: 1),
        start <= selection.location, selection.upperBound <= end + 1
      {
        return (
          NSRange(location: start + 1, length: middle.location - start - 1),
          NSRange(location: middle.upperBound, length: end - middle.upperBound)
        )
      }
      search = NSRange(
        location: middle.upperBound, length: search.upperBound - middle.upperBound)
    }
  }

  /// The place of the bracket `partner` that closes what `bracket` opened, looked for from `place` on, step by step.
  private static func partner(
    of bracket: Unicode.Scalar, as partner: Unicode.Scalar, in text: NSString, from place: Int,
    by step: Int
  ) -> Int? {
    var (place, depth) = (place, 0)
    while place >= 0, place < text.length {
      let character = UInt32(text.character(at: place))
      if character == bracket.value { depth += 1 }
      if character == partner.value {
        if depth == 0 { return place }
        depth -= 1
      }
      place += step
    }
    return nil
  }

  struct Rendered: Equatable {
    let styled: AttributedString
    let isHeading: Bool
  }

  static func render(line: String) -> Rendered {
    let parsed = InlineMarkdown.parse(line: line)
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
}

/// Marks that stand on both sides of a text inside a line: a run of one character, of which `length` make the mark.
///
/// Bold and italic share the character, so a run is read by its length: one is italic's, two are bold's, three are both.
private struct InlineMark {
  let character: Character
  let length: Int

  static let bold = InlineMark(character: "*", length: 2)
  static let italic = InlineMark(character: "*", length: 1)
  static let code = InlineMark(character: "`", length: 1)

  private var text: String { String(repeating: character, count: length) }

  func changes(in text: NSString, over selection: NSRange) -> [Markdown.Change] {
    let start = Markdown.line(of: text, at: selection.location).location
    let end = Markdown.line(of: text, at: selection.upperBound).upperBound
    let before = marks(
      in: text, NSRange(location: start, length: selection.location - start),
      besideTheSelection: .atTheEnd)
    let inside = marks(in: text, selection, besideTheSelection: .none)
    let after = marks(
      in: text, NSRange(location: selection.upperBound, length: end - selection.upperBound),
      besideTheSelection: .atTheStart)

    if standsBetweenItsMarks(selection, in: text) {
      return [
        removal(at: selection.location - length), removal(at: selection.upperBound),
      ]
    }
    let isOpenBefore = before.count % 2 == 1
    if inside.isEmpty, isOpenBefore, let opening = before.last, let closing = after.first {
      return [removal(at: opening), removal(at: closing)]
    }
    if inside.count == 2, inside[0] == selection.location,
      inside[1] == selection.upperBound - length
    {
      return inside.map(removal)
    }
    // Where a part is marked already, or the selection cuts a marked part, the marks inside go and one pair stands
    // round the whole.
    var marked = (before: isOpenBefore, after: (isOpenBefore != (inside.count % 2 == 1)))
    var taken = inside
    if marked.after, after.isEmpty {
      // A mark with no partner is a character that was typed
      marked = (false, false)
      taken = []
    }
    let opening = Markdown.Change(
      range: NSRange(location: selection.location, length: 0), text: self.text)
    let closing = Markdown.Change(
      range: NSRange(location: selection.upperBound, length: 0), text: self.text, closes: true)
    return (marked.before ? [] : [opening]) + taken.map(removal) + (marked.after ? [] : [closing])
  }

  private func removal(at place: Int) -> Markdown.Change {
    Markdown.Change(range: NSRange(location: place, length: length))
  }

  private func standsBetweenItsMarks(_ selection: NSRange, in text: NSString) -> Bool {
    let before = run(in: text, from: selection.location - 1, by: -1)
    let after = run(in: text, from: selection.upperBound, by: 1)
    guard before >= length, after >= length else { return false }
    // Two on each side are bold's
    return length > 1 || before % 2 == 1 || after % 2 == 1
  }

  private func run(in text: NSString, from place: Int, by step: Int) -> Int {
    var place = place
    var count = 0
    while place >= 0, place < text.length, isMark(text.character(at: place)) {
      count += 1
      place += step
    }
    return count
  }

  private func isMark(_ unit: unichar) -> Bool {
    character.utf16.first == unit
  }

  private enum Side { case none, atTheStart, atTheEnd }

  /// The places of the marks in `range`. A run with a space on both sides is no mark, but one beside the selection.
  private func marks(in text: NSString, _ range: NSRange, besideTheSelection side: Side) -> [Int] {
    var places: [Int] = []
    var place = range.location
    while place < range.upperBound {
      let count = min(run(in: text, from: place, by: 1), range.upperBound - place)
      guard count > 0 else {
        place += 1
        continue
      }
      let isBeside =
        side == .atTheStart && place == range.location
        || side == .atTheEnd && place + count == range.upperBound
      if isBeside || !isSpace(text, place - 1) || !isSpace(text, place + count) {
        places += (0..<(length == 1 ? count % 2 : count / length)).map { place + $0 * length }
      }
      place += count
    }
    return places
  }

  private func isSpace(_ text: NSString, _ place: Int) -> Bool {
    guard place >= 0, place < text.length else { return true }
    return Unicode.Scalar(text.character(at: place)).map(\.properties.isWhitespace) ?? false
  }
}
