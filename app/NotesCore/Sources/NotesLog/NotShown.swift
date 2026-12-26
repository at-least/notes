/// A value that no log, print or message of a stop shows anything of: a password, a key, a note's text or its title, or a
/// blob of a note or of the keyring.
///
/// A type of the model, the store, the sync or the server's client takes it where it holds one of these itself, as a text, as
/// bytes or as a digest of a text. The views and the editor do not, which hold what is typed and shown as a `String`, nor
/// does what holds a key as CryptoKit's `SymmetricKey`, which shows nothing of it. What holds such a type, an enum, an
/// optional or a struct around it, then shows the rest of itself and nothing of it. What the type holds can still
/// be read by name, and a text read so is a text like any other: a log line takes none (`LogLine`).
public protocol NotShown: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
}

extension NotShown {
  public var description: String { "\(Self.self), not shown" }
  public var debugDescription: String { description }
  /// What `dump` walks.
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}
