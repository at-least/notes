public import NotesCrypto

/// A literal stands in the source for anybody to read, so a test alone writes a password as one: the shipped modules have no
/// such conformance, and a literal in them does not compile.
extension NotesCrypto::Password: Swift.ExpressibleByStringLiteral {
  public init(stringLiteral value: String) {
    self.init(value)
  }
}
