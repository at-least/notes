import Foundation
import Testing

@testable import NotesAPI

/// The server's look at a body holds the same rule (`aBodyThatIsNotASCIIOrHasAnEscapeOfACharacterIsRefusedWithThePlace`,
/// server/Tests/AcceptanceTests), and refuses there what is written out here.
struct ASCIIAloneTests {
  struct Body: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let came: Data
    let written: String

    init(_ what: String, _ came: Data, written: String) {
      (testDescription, self.came, self.written) = (what, came, written)
    }
  }

  @Test(arguments: [
    Body("a byte of 0", Data([0x61, 0x00, 0x62]), written: "a<00>b"),
    Body("the last byte of ASCII, and the one past it", Data([0x7F, 0x80]), written: "\u{7F}<80>"),
    Body("a mark", Data("a\u{301}".utf8), written: "a<CC><81>"),
    // The two bytes of the mark U+0301 are ASCII, each by itself
    Body(
      "UTF-16, low byte first", Data([0x61, 0x00, 0x01, 0x03]), written: "a<00>\u{1}\u{3}"),
    Body(
      "UTF-16, high byte first", Data([0x00, 0x61, 0x03, 0x01]), written: "<00>a\u{3}\u{1}"),
    Body("an escaped mark", Data(#"a\u0301"#.utf8), written: #"a\\u0301"#),
    Body(
      "an escape after an escaped backslash", Data(#"\\\u0301"#.utf8), written: #"\\\\u0301"#),
    Body(
      "a u after an escaped backslash, beside a mark", Data("\\\\u0301 \u{301}".utf8),
      written: #"\\u0301 <CC><81>"#),
  ])
  func whatIsNotASCIIAndTheBackslashOfAUnicodeEscapeAreWrittenOut(body: Body) {
    #expect(String(decoding: WireForm.asciiAlone(body.came), as: UTF8.self) == body.written)
  }

  @Test(arguments: [#"{"e\\u0301":1}"#, #"{"a\/b\n\"\t":1}"#, "\u{1}\u{7F}", ""])
  func aBodyOfASCIIWithNoSuchEscapeStaysAsItCame(body: String) {
    let came = Data(body.utf8)
    #expect(WireForm.asciiAlone(came) == came)
  }
}
