import Foundation
import NotesLog
import NotesSync
import SwiftUI

enum Markdown {
  enum Tool: CaseIterable {
    case heading, bold, italic, code, link, list
  }

  struct Edited: Equatable, NotShown {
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
  fileprivate struct Change: NotShown {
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
    let markers = lines.map { lineMarkers(of: text, line: $0) }
    if markers.allSatisfy({ $0.list != nil }) {
      return markers.compactMap { $0.list.map { Change(range: $0) } }
    }
    return markers.filter { $0.list == nil }.map {
      Change(range: NSRange(location: $0.placeOfAList, length: 0), text: listMarker)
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

  /// A line can have both, in either order: each button finds its own behind the other's, and behind the indentation of a
  /// list's line that was made a heading, whose mark stands at the line's start, as it makes no heading elsewhere. A list's
  /// mark goes behind that indentation too, so that the line without the heading's is a list's row of the same depth.
  private static func lineMarkers(of text: NSString, line: NSRange) -> (
    list: NSRange?, heading: NSRange?, placeOfAList: Int
  ) {
    var markers: (list: NSRange?, heading: NSRange?, placeOfAList: Int) = (
      nil, nil, endOfIndentation(of: text, line: line)
    )
    var at = line.location
    while true {
      at = endOfIndentation(
        of: text, line: NSRange(location: at, length: line.upperBound - at))
      let rest = NSRange(location: at, length: line.upperBound - at)
      let list = text.range(of: "^- ", options: .regularExpression, range: rest)
      let heading = text.range(of: "^#+ ", options: .regularExpression, range: rest)
      if markers.list == nil, list.length > 0 {
        markers.list = list
        at = list.upperBound
      } else if markers.heading == nil, heading.length > 0 {
        markers.heading = heading
        at = heading.upperBound
        let behind = endOfIndentation(
          of: text, line: NSRange(location: at, length: line.upperBound - at))
        if heading.location == line.location, behind > at { markers.placeOfAList = behind }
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
    while let last = lines.last, startOfTheLine(after: last, in: text) < selection.upperBound {
      lines.append(line(of: text, at: startOfTheLine(after: last, in: text)))
    }
    return lines
  }

  /// The line at `place`, without its end. Lines end where `lines(of:)` parts them: at each character of
  /// `CharacterSet.newlines`, and "\r\n" is one end.
  static func line(of text: NSString, at place: Int) -> NSRange {
    // Between the two of a "\r\n" is the line that the pair ends
    let place = isInsideAPair(text, place) ? place - 1 : place
    let before = text.rangeOfCharacter(
      from: .newlines, options: .backwards, range: NSRange(location: 0, length: place))
    let start = before.location == NSNotFound ? 0 : before.upperBound
    let after = text.rangeOfCharacter(
      from: .newlines, range: NSRange(location: place, length: text.length - place))
    let end = after.location == NSNotFound ? text.length : after.location
    return NSRange(location: start, length: end - start)
  }

  /// Past the text's end where `line` is the last.
  private static func startOfTheLine(after line: NSRange, in text: NSString) -> Int {
    line.upperBound + (isInsideAPair(text, line.upperBound + 1) ? 2 : 1)
  }

  private static func isInsideAPair(_ text: NSString, _ place: Int) -> Bool {
    place > 0 && place < text.length && text.character(at: place - 1) == 0x0D
      && text.character(at: place) == 0x0A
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

  /// The link that holds the whole selection, its marks included; a caret at one of its ends is beside it. Brackets inside
  /// the label and the address are theirs where they come in pairs, and one of another paragraph is none of the link's.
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
      let paragraph = paragraph(of: text, at: middle.location)
      if let start = partner(
        of: "]", as: "[", in: text, from: middle.location - 1, by: -1, inside: paragraph),
        let end = partner(
          of: "(", as: ")", in: text, from: middle.upperBound, by: 1, inside: paragraph),
        start <= selection.location, selection.upperBound <= end + 1,
        selection.length > 0 || (start < selection.location && selection.location <= end)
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

  /// The lines round `place` up to a blank one. A line with the mark of a list or a heading begins a paragraph, and a
  /// heading is one line.
  private static func paragraph(of text: NSString, at place: Int) -> NSRange {
    let own = line(of: text, at: place)
    var (start, end) = (own.location, own.upperBound)
    var first = own
    while start > 0, !beginsAParagraph(text, line: first) {
      first = line(of: text, at: start - 1)
      if isBlank(text, line: first) || lineMarkers(of: text, line: first).heading != nil { break }
      start = first.location
    }
    var last = own
    while end < text.length, lineMarkers(of: text, line: last).heading == nil {
      last = line(of: text, at: startOfTheLine(after: last, in: text))
      if isBlank(text, line: last) || beginsAParagraph(text, line: last) { break }
      end = last.upperBound
    }
    return NSRange(location: start, length: end - start)
  }

  private static func beginsAParagraph(_ text: NSString, line: NSRange) -> Bool {
    let markers = lineMarkers(of: text, line: line)
    return markers.list != nil || markers.heading != nil
  }

  private static func isBlank(_ text: NSString, line: NSRange) -> Bool {
    text.substring(with: line).allSatisfy(\.isWhitespace)
  }

  /// The place of the bracket `partner` that closes what `bracket` opened, looked for in `range` from `place` on, step by
  /// step.
  private static func partner(
    of bracket: Unicode.Scalar, as partner: Unicode.Scalar, in text: NSString, from place: Int,
    by step: Int, inside range: NSRange
  ) -> Int? {
    var (place, depth) = (place, 0)
    while place >= range.location, place < range.upperBound {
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

  struct Rendered: Equatable, NotShown {
    let styled: AttributedString
    let isHeading: Bool
  }

  /// The lines the Preview shows, without their ends: `Character.isNewline`'s, whose "\r\n" is one character.
  static func lines(of text: String) -> [String] {
    text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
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

/// Marks that stand on both sides of a text inside a line: a run of one character.
///
/// Bold and italic share the character, so a run is read by its length: one is italic's, two are bold's, three are both.
/// Backticks are not shared: a run of any length is one mark, which a run of the same length closes, and one of another
/// length between the two is text.
///
/// The same character is typed for itself, as in `5*3`. So two marks are a pair only where what stands beside them leaves
/// no other reading: the first can but open, the second can but close, and no mark is between them. Any other one stays, as
/// a press that writes marks too many is taken back by a second one, and nothing brings back a character that was typed.
private struct InlineMark: Equatable {
  let character: Character
  /// Of the mark that a press writes, and of each mark in a run where a run can hold more than one.
  let length: Int
  var isAWholeRun = false

  static let bold = InlineMark(character: "*", length: 2)
  static let italic = InlineMark(character: "*", length: 1)
  static let code = InlineMark(character: "`", length: 1, isAWholeRun: true)

  private func text(ofLength length: Int) -> String {
    String(repeating: character, count: length)
  }

  private struct Mark {
    enum Role { case opens, closes, unknown }

    let range: NSRange
    let role: Role
  }

  private struct Pair {
    let opening: Mark
    let closing: Mark
  }

  func changes(in text: NSString, over selection: NSRange) -> [Markdown.Change] {
    let marks = marks(in: text, around: selection)
    let pairs = pairs(of: marks) { $0.role == .opens && $1.role == .closes }
    let around = pairs.first {
      $0.opening.range.location < selection.location
        && $0.closing.range.location >= selection.upperBound
    }
    let before = run(in: text, from: selection.location - 1, by: -1)
    let after = run(in: text, from: selection.upperBound, by: 1)
    // Runs of backticks that differ in length: a press wrote one on each side beside those that were typed, or all were
    let isInDoubt = isAWholeRun && before > 0 && after > 0 && before != after
    if let around, isAWholeRun, around.opening.range.upperBound < selection.location,
      around.closing.range.location > selection.upperBound
    {
      // What stands right beside the selection is the text of this code. Round a caret it is one run, which a press parted
      if !isInDoubt { return removal(of: around) }
      if selection.length > 0 { return joining([], to: selection) }
    }
    if let beside = marksBeside(selection, in: text) { return beside }
    if isInDoubt { return joining([], to: selection) }
    if let around { return removal(of: around) }

    let inside = marks.filter {
      $0.range.location >= selection.location && $0.range.upperBound <= selection.upperBound
    }
    if let first = inside.first, let last = inside.last,
      first.range.location == selection.location, last.range.upperBound == selection.upperBound,
      inside.filter({ $0.range.length == first.range.length }).count == 2,
      last.range.length == first.range.length
    {
      return removal(of: Pair(opening: first, closing: last))
    }
    let touched = pairs.filter {
      $0.closing.range.location >= selection.location
        && $0.opening.range.location < selection.upperBound
    }
    return joining(touched, to: selection)
  }

  /// One pair of marks round the whole selection. Where a part of it is marked already, or it cuts a marked part, by the
  /// pairs `joined`, their marks inside go and those outside stay.
  private func joining(_ joined: [Pair], to selection: NSRange) -> [Markdown.Change] {
    // A shorter mark than one that goes could stand in the text as well, and would end the whole there
    let mark = self.text(
      ofLength: joined.map(\.opening.range.length).reduce(length, max))
    var opening = Markdown.Change(
      range: NSRange(location: selection.location, length: 0), text: mark)
    var closing = Markdown.Change(
      range: NSRange(location: selection.upperBound, length: 0), text: mark, closes: true)
    var taken: [Markdown.Change] = []
    for pair in joined {
      if pair.opening.range.location < selection.location {
        opening.range = pair.opening.range
      } else {
        taken.append(Markdown.Change(range: pair.opening.range))
      }
      if pair.closing.range.location >= selection.upperBound {
        closing.range = pair.closing.range
      } else {
        taken.append(Markdown.Change(range: pair.closing.range))
      }
    }
    return [opening] + taken + [closing]
  }

  private func removal(of pair: Pair) -> [Markdown.Change] {
    [Markdown.Change(range: pair.opening.range), Markdown.Change(range: pair.closing.range)]
  }

  /// The removal of the marks right beside the selection, which are a pair as a press writes them, whatever stands round
  /// them. Nil where one side has none, and where one of them is a part of another pair.
  private func marksBeside(
    _ selection: NSRange, in text: NSString
  ) -> [Markdown.Change]? {
    let before = run(in: text, from: selection.location - 1, by: -1)
    let after = run(in: text, from: selection.upperBound, by: 1)
    guard isBetweenRuns(selection, in: text) else { return nil }
    func removal(ofLength taken: Int) -> [Markdown.Change] {
      [
        Markdown.Change(range: NSRange(location: selection.location - taken, length: taken)),
        Markdown.Change(range: NSRange(location: selection.upperBound, length: taken)),
      ]
    }
    if isAWholeRun, before == after { return removal(ofLength: before) }
    if self == .bold { return removal(ofLength: length) }
    // Two on each side are bold's
    if self == .italic, before.isMultiple(of: 2), after.isMultiple(of: 2) { return nil }
    let changes = removal(ofLength: length)
    // Round a caret they are one run, which a press parted
    if selection.length == 0 { return changes }
    let left = NSMutableString(string: text)
    for change in changes.reversed() { left.deleteCharacters(in: change.range) }
    let shared = self == .italic ? InlineMark.bold : self
    let isAnotherBroken =
      shared.countOfPairs(
        in: left,
        around: NSRange(location: selection.location - length, length: selection.length))
      < shared.countOfPairs(in: text, around: selection)
    return isAnotherBroken ? nil : changes
  }

  /// Whether a run that is long enough for a mark stands right beside the selection, on both of its sides.
  private func isBetweenRuns(_ selection: NSRange, in text: NSString) -> Bool {
    run(in: text, from: selection.location - 1, by: -1) >= length
      && run(in: text, from: selection.upperBound, by: 1) >= length
  }

  /// The pairs that a press may break, of which one mark that can but open or close is enough, or the place right beside the
  /// selection: in doubt they are left whole.
  private func countOfPairs(in text: NSString, around selection: NSRange) -> Int {
    let isBetweenRuns = isBetweenRuns(selection, in: text)
    // A run of backticks that the selection cuts is one mark all the same
    let marks =
      isAWholeRun
      ? marks(in: text, lines(of: text, touchedBy: selection))
      : marks(in: text, around: selection)
    return pairs(of: marks) { opening, closing in
      if !isAWholeRun, isBetweenRuns, opening.range.location < selection.location,
        closing.range.location >= selection.upperBound
      {
        return true
      }
      return opening.role != .closes && closing.role != .opens
        && (opening.role == .opens || closing.role == .closes)
    }.count
  }

  /// Each mark with the next one of its length, where `isPair` says that they are one. What is between them is in no other.
  private func pairs(of marks: [Mark], where isPair: (Mark, Mark) -> Bool) -> [Pair] {
    var pairs: [Pair] = []
    var index = 0
    while index < marks.count {
      let opening = marks[index]
      let next = marks[(index + 1)...].firstIndex { $0.range.length == opening.range.length }
      if let next, isPair(opening, marks[next]) {
        pairs.append(Pair(opening: opening, closing: marks[next]))
        index = next + 1
      } else {
        index += 1
      }
    }
    return pairs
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

  /// The marks of the lines that the selection touches, in the text's order.
  private func marks(in text: NSString, around selection: NSRange) -> [Mark] {
    let lines = lines(of: text, touchedBy: selection)
    return marks(
      in: text,
      NSRange(location: lines.location, length: selection.location - lines.location))
      + marks(in: text, selection)
      + marks(
        in: text,
        NSRange(location: selection.upperBound, length: lines.upperBound - selection.upperBound),
        isBehindTheSelection: true)
  }

  private func lines(of text: NSString, touchedBy selection: NSRange) -> NSRange {
    let start = Markdown.line(of: text, at: selection.location).location
    let end = Markdown.line(of: text, at: selection.upperBound).upperBound
    return NSRange(location: start, length: end - start)
  }

  /// The marks in `range`, in the text's order, but for those that can neither open nor close.
  private func marks(
    in text: NSString, _ range: NSRange, isBehindTheSelection: Bool = false
  ) -> [Mark] {
    var marks: [Mark] = []
    var place = range.location
    while place < range.upperBound {
      let count = min(run(in: text, from: place, by: 1), range.upperBound - place)
      guard count > 0 else {
        place += 1
        continue
      }
      let role = role(
        ofTheRunAt: place, in: text,
        isRightBehindTheSelection: isBehindTheSelection && place == range.location)
      if let role {
        marks += rangesOfMarks(inTheRunAt: place, ofLength: count).map {
          Mark(range: $0, role: role)
        }
      }
      place += count
    }
    return marks
  }

  private func rangesOfMarks(inTheRunAt place: Int, ofLength count: Int) -> [NSRange] {
    if isAWholeRun { return [NSRange(location: place, length: count)] }
    let marks = length == 1 ? count % 2 : count / length
    return (0..<marks).map { NSRange(location: place + $0 * length, length: length) }
  }

  /// A mark opens where a character that is no space follows it, and closes where one stands before it. Between two such
  /// characters it can do both, but where one of them is a bracket or a sentence's end that says which.
  private func role(
    ofTheRunAt place: Int, in text: NSString, isRightBehindTheSelection: Bool
  ) -> Mark.Role? {
    let start = place - run(in: text, from: place - 1, by: -1)
    let end = place + run(in: text, from: place, by: 1)
    let opens = !isSpace(text, end)
    let closes = !isSpace(text, start - 1)
    if opens, closes {
      let isAfterAnOpeningBracket = isPunctuation(
        text, start - 1, [.openPunctuation, .initialPunctuation])
      let isBeforeAnEnd = isEndOfAPart(text, end)
      if isAfterAnOpeningBracket == isBeforeAnEnd { return .unknown }
      return isAfterAnOpeningBracket ? .opens : .closes
    }
    if opens { return .opens }
    if closes { return .closes }
    // A space was typed last between the marks of a press, at the line's end
    return isRightBehindTheSelection && Markdown.line(of: text, at: place).upperBound == end
      ? .closes : nil
  }

  private func isEndOfAPart(_ text: NSString, _ place: Int) -> Bool {
    if isPunctuation(text, place, [.closePunctuation, .finalPunctuation]) { return true }
    guard let scalar = scalar(text, place) else { return false }
    if "、。，；：！？".unicodeScalars.contains(scalar) { return true }
    // `5*.3` is a product
    return ".,;:!?".unicodeScalars.contains(scalar) && isSpace(text, place + 1)
  }

  private func isPunctuation(
    _ text: NSString, _ place: Int, _ kinds: [Unicode.GeneralCategory]
  ) -> Bool {
    scalar(text, place).map { kinds.contains($0.properties.generalCategory) } ?? false
  }

  private func isSpace(_ text: NSString, _ place: Int) -> Bool {
    guard place >= 0, place < text.length else { return true }
    return scalar(text, place)?.properties.isWhitespace ?? false
  }

  /// Nil outside of the text, and for a half of a character that takes two places, which is no space and no punctuation.
  private func scalar(_ text: NSString, _ place: Int) -> Unicode.Scalar? {
    guard place >= 0, place < text.length else { return nil }
    return Unicode.Scalar(text.character(at: place))
  }
}
