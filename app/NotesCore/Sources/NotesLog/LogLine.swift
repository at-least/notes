public import Foundation

/// The words of a line of the log, or of the message of a stop: literals of the program, and values that can hold no password,
/// no key and nothing of a note's text or title.
///
/// Which values those are is said by the overloads of `appendInterpolation`, here and beside the types that have one of their
/// own: another value does not compile, and a `String` is none of them, as nothing says what it holds.
public struct LogLine: ExpressibleByStringInterpolation, Equatable, Sendable,
  CustomStringConvertible
{
  package let text: String

  public var description: String { text }

  public init(stringLiteral value: StaticString) {
    text = value.description
  }

  public init(stringInterpolation: Interpolation) {
    text = stringInterpolation.text
  }

  /// The literals are `StaticString`s, which no running program can make.
  public struct Interpolation: StringInterpolationProtocol, Sendable {
    fileprivate var text = ""

    public init(literalCapacity: Int, interpolationCount: Int) {
      text.reserveCapacity(literalCapacity)
    }

    public mutating func appendLiteral(_ literal: StaticString) { text += literal.description }

    /// For the overloads beside the types that this module does not know: whoever writes one says there why its words can be
    /// read by anybody.
    package mutating func append(words: String) { text += words }

    public mutating func appendInterpolation(_ line: LogLine) { text += line.text }
    /// A name that the program's source holds: a function's (`#function`), a case's.
    public mutating func appendInterpolation(_ name: StaticString) { text += name.description }
    public mutating func appendInterpolation(_ number: some BinaryInteger) { text += "\(number)" }
    public mutating func appendInterpolation(_ answer: Bool) { text += "\(answer)" }
    public mutating func appendInterpolation(_ time: Duration) { text += "\(time)" }

    /// A text of the running program, refused with what to write.
    @available(
      *, unavailable,
      message:
        "a String can hold a password or a note's text: write id:, ids: or epoch: before one of these, path: before a file's URL, or give the text the type LogLine or StaticString where it is the program's own words"
    )
    public mutating func appendInterpolation(_ text: String) {}

    /// The place of a file, which a person or the system named, and no note.
    public mutating func appendInterpolation(path file: URL) {
      text += file.isFileURL ? file.path : "an address that is no file's"
    }

    /// How long a text is that the line is not to show, and nothing of the text.
    public mutating func appendInterpolation(lengthOf text: String) {
      self.text += "a text of \(text.utf8.count) bytes"
    }

    /// The name of the value's type, and nothing of the value.
    public mutating func appendInterpolation(typeOf value: Any?) {
      text += value.map { "\(type(of: $0))" } ?? "nothing"
    }

    /// The line that an `ErrorForTheLog` gives of itself. Of any other its type, its domain and its code alone, as its
    /// words can quote what it was found in: an `EncodingError` the value, a `DecodingError` a part of the input.
    public mutating func appendInterpolation(_ error: any Error) {
      if let itself = error as? any ErrorForTheLog {
        text += itself.lineInTheLog.text
        return
      }
      let system = error as NSError
      text += "\(type(of: error)) (\(system.domain) \(system.code))"
    }
  }
}

/// An error that says itself what a line of the log holds of it. That is a `LogLine` as any other, so what the error carries
/// as a text comes into it by an overload that takes such a text, or not at all.
public protocol ErrorForTheLog: Error {
  var lineInTheLog: LogLine { get }
}
