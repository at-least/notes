public import NotesLog

// What a line may hold of the values that go to the server and come from it.

extension LogLine.Interpolation {
  /// A note's id, a UUID that this device or another made, in capitals too, which `NoteIDNotLowercase` is about: a text of
  /// another form is not shown.
  public mutating func appendInterpolation(id: String) {
    append(
      words: WireForm.isNoteID(id.lowercased()) ? id : Self.instead(of: id, whichIsNo: "note's id"))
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

  /// The first 40 Unicode scalars of a text that an answer of the server held, as a single character has no greatest length.
  /// It can quote whatever the server sends: to the server go a note's text and a key sealed alone, and no password. It is for
  /// no text from elsewhere.
  public mutating func appendInterpolation(textOfTheServer text: String) {
    let shown = text.unicodeScalars.prefix(40)
    append(words: "\"\(String(shown))\"\(shown.endIndex < text.endIndex ? " and more" : "")")
  }

  /// The place of a field in an answer, as `notes[3].id`: the names that this module's `CodingKeys` spell, and numbers.
  mutating func appendInterpolation(placeInAnAnswer path: [any CodingKey]) {
    let place = path.reduce(into: "") { place, key in
      if let index = key.intValue {
        place += "[\(index)]"
      } else {
        place += (place.isEmpty ? "" : ".") + key.stringValue
      }
    }
    append(words: place)
  }

  private static func instead(of text: String, whichIsNo kind: String) -> String {
    "(a text of \(text.utf8.count) bytes that is no \(kind))"
  }
}
