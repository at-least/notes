public import NotesLog

/// A password, from where it leaves the field that it was typed into. Its text is read in this module alone, by
/// `NotesCrypto.bytes(ofPassword:)`: whoever else holds one can compare it, hand it on and derive a key from it.
///
/// Two are equal where Swift's `==` says so of their texts, which takes for one the spellings that one key is derived from.
public struct Password: Equatable, Sendable, NotShown {
  let text: String

  public init(_ typed: String) {
    text = typed
  }
}

/// A literal is in the program's source for anybody to read: only a test writes one.
extension Password: ExpressibleByStringLiteral {
  public init(stringLiteral value: String) {
    self.init(value)
  }
}
