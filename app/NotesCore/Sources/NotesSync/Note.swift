import CryptoKit
public import Foundation
import NotesAPI
public import NotesCrypto

/// What a note that is there holds.
public enum Content: Equatable, Sendable {
  case text(String)
  case locked(LockedNote)
}

/// A note that is there: one whose delete waits to go up is none, and only the store and the sync know of it.
public struct Note: Identifiable, Sendable, Equatable {
  public let id: String
  public let content: Content
  public let updatedAt: Int
  /// Whether something of it is still to go up.
  public let isWaiting: Bool

  public var text: String? {
    guard case .text(let text) = content else { return nil }
    return text
  }

  public var blob: LockedNote? {
    guard case .locked(let blob) = content else { return nil }
    return blob
  }

  public var isLocked: Bool { blob != nil }

  /// The first non-empty line as the list shows it, read without its Markdown markers.
  ///
  /// A line that reads blank that way (`[](url)`) stays as written. Sync's sentences and the conflict copy's line
  /// quote this same name.
  ///
  /// - Complexity: O(n) in the length of the text up to the end of that line.
  public static func title(of text: String?) -> String {
    title(of: text, readingOfItsLine: .max)
  }

  /// The title as the first `most` characters of its line give it. A marker whose other end is past them stays as written.
  static func title(of text: String?, readingOfItsLine most: Int) -> String {
    guard let text,
      // Every newline is one of the set
      let start = text.unicodeScalars.firstIndex(where: {
        !CharacterSet.whitespacesAndNewlines.contains($0)
      })
    else { return "New Note" }
    var read = 0
    let line = text[start...].prefix { character in
      read += 1
      return read <= most && !character.isNewline
    }
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    let plain = InlineMarkdown.plain(line: trimmed)
    return plain.isEmpty ? trimmed : plain
  }

  /// The one way a note's edit date is written: the list's row, the left-notes sentence and sync's sentences name
  /// a note by it, so a note is found by what its row says.
  ///
  /// The anchored style describes its anchor as seen from the date it formats: the edit time is the anchor, `now`
  /// the date formatted.
  public static func relativeDate(of editedAt: Int, now: Int, locale: Locale, calendar: Calendar)
    -> String
  {
    var style = Date.AnchoredRelativeFormatStyle(
      anchor: date(milliseconds: editedAt), presentation: .named)
    style.locale = locale
    style.calendar = calendar
    return style.format(date(milliseconds: now))
  }

  private static func date(milliseconds: Int) -> Date {
    Date(timeIntervalSince1970: Double(milliseconds) / 1000)
  }
}

/// A row of the store. The three columns `text`, `blob` and `deleted` are read into its body in one place, the store's
/// row reader.
struct StoredNote: Equatable, Sendable {
  enum Body: Equatable, Sendable {
    case living(Content)
    /// A delete waiting to upload: an accepted delete removes the row.
    case deleted
  }

  let id: String
  let body: Body
  let updatedAt: Int
  /// What this content was made from.
  let base: SavedVersions
  let waiting: Waiting
  /// The blobs that were put for this note and got no answer: the server may hold any of them.
  let sent: [SentHash]
  /// The conflict copy that holds what was typed into this note here before another device's lock, which it holds, was
  /// taken over it.
  let typedCopy: String?
  let revision: Int

  /// The note, where it is there.
  var note: Note? {
    guard case .living(let content) = body else { return nil }
    return Note(id: id, content: content, updatedAt: updatedAt, isWaiting: waiting != .no)
  }

  /// The revision of a row the sync inserts (a pulled note, a conflict copy). The app's
  /// writes take 1 and up from the store's counter, never a value used before, so a sync's guard read before an
  /// app write never matches the row that write left.
  static let syncInsertRevision = 0
}

/// A note as the delete that took it found it, which `LocalStore.restore` alone takes.
public struct DeletedNote: Equatable, Sendable {
  public let id: String
  let content: Content
  let updatedAt: Int
  let base: SavedVersions
  let sent: [SentHash]
  let typedCopy: String?
}

/// What a note has to send, by the names its column holds.
enum Waiting: String, Equatable, Sendable {
  case no
  /// A change of the person's that no accepted save has caught up with.
  case edited
  /// The same text sealed under another password. A note that is `edited` stays so.
  case rewrapped
  /// Nothing changed, but the server no longer has this version.
  case lost
}

/// The SHA-256 of a blob on the wire, in hex. A note is sealed anew at each put, so it names one put and no text.
struct SentHash: Equatable, Hashable, Codable, Sendable {
  private let hex: String

  init(of blob: Data) {
    hex = SHA256.hash(data: blob).map { byte in
      let digits = String(byte, radix: 16)
      return digits.count == 1 ? "0" + digits : digits
    }.joined()
  }

  init(from decoder: any Decoder) throws {
    hex = try decoder.singleValueContainer().decode(String.self)
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(hex)
  }
}

/// One line of Markdown as the app reads it: inline syntax (AttributedString's inline parser) and a `#`–`###` heading
/// marker; lists and fences stay literal.
public enum InlineMarkdown: Sendable {
  public struct Parsed: Sendable {
    public var styled: AttributedString
    /// The heading's level, its count of `#` markers, 1 to 3; 0 for a line that is no heading.
    public var headingLevel: Int
  }

  public static func parse(line: String) -> Parsed {
    var styled =
      (try? AttributedString(
        markdown: line,
        options: AttributedString.MarkdownParsingOptions(
          interpretedSyntax: .inlineOnlyPreservingWhitespace)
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
