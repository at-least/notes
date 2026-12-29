extension String {
  /// This text as one word of the shell. Every command that a refusal names has its path by this, as a person pastes the command,
  /// and a path with a space or a quote would there be other words. It is quoted always, so that each command reads alike.
  public var asOneWordOfTheShell: String {
    "'" + split(separator: "'", omittingEmptySubsequences: false).joined(separator: #"'\''"#) + "'"
  }
}
