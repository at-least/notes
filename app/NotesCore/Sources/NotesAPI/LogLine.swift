public import NotesLog

// What a line may hold of the values that go to the server and come from it.

extension LogLine.Interpolation {
  /// A note's id, which this device or another made: a text of another form is not shown.
  public mutating func appendInterpolation(id: String) {
    append(words: WireForm.isNoteID(id) ? id : Self.instead(of: id, whichIsNo: "note's id"))
  }

  /// Each once and in order, or `none`.
  public mutating func appendInterpolation(ids: some Collection<String>) {
    if ids.isEmpty { append(words: "none") }
    for (place, id) in Set(ids).sorted().enumerated() {
      if place > 0 { append(words: " ") }
      appendInterpolation(id: id)
    }
  }

  /// The name that the server gives one of its starts, 32 hex digits. The contract lets an epoch be any 1 to 32 letters and
  /// digits, as a password can be too, so one of another form is not shown.
  public mutating func appendInterpolation(epoch: String) {
    let isAStarts = epoch.utf8.count == 32 && epoch.utf8.allSatisfy(WireForm.isLowercaseHex)
    append(words: isAStarts ? epoch : Self.instead(of: epoch, whichIsNo: "server's epoch"))
  }

  /// Epochs and numbers.
  public mutating func appendInterpolation(_ versions: SavedVersions) {
    append(words: versions.json)
  }

  private static func instead(of text: String, whichIsNo kind: String) -> String {
    "(a text of \(text.utf8.count) bytes that is no \(kind))"
  }
}

/// Its words quote a number, or the first scalars of a field of the server's that has not the contract's form (`Wire.swift`):
/// the server is sent a note's text and a key sealed alone, and no password.
extension RefusedAnswer: ErrorForTheLog {}

/// Its words quote numbers, and those of a `RefusedAnswer`.
extension NotesAPIError: ErrorForTheLog {}
