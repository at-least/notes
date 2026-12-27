public import Foundation
public import NotesAPI
public import Testing

@testable public import NotesCrypto
@testable public import NotesSync

// What a failed expectation says of values that show nothing of themselves anywhere else: what a test holds is its own.
// The app's tests compile this file too, so
// the types are written with their modules: `@retroactive` would be right in one of the two builds alone.

extension NotesSync.Content: Testing.CustomTestStringConvertible {
  public var testDescription: String {
    switch self {
    case .text(let text): "text(\(text.debugDescription))"
    case .locked(let locked): "locked(\(locked.bytes.base64EncodedString()))"
    }
  }
}

extension NotesCrypto::Password: Testing.CustomTestStringConvertible {
  public var testDescription: String { "Password(\(text.debugDescription))" }
}

extension NotesAPI::KeyringResponse: Testing.CustomTestStringConvertible {
  public var testDescription: String {
    "KeyringResponse(version: \(version), blob: \(blob.base64EncodedString()))"
  }
}

extension NotesAPI::NoteContent: Testing.CustomTestStringConvertible {
  public var testDescription: String {
    switch self {
    case .live(let blob): "live(\(blob.base64EncodedString()))"
    case .deleted: "deleted"
    }
  }
}

extension NotesSync::RefusedNote: Testing.CustomTestStringConvertible {
  public var testDescription: String {
    switch self {
    case .titled(let title, let lineGoesOn):
      "titled(\(title.debugDescription), lineGoesOn: \(lineGoesOn))"
    case .locked(let editedAt): "locked(editedAt: \(editedAt))"
    }
  }
}

extension NotesSync.SyncStatus: Testing.CustomTestStringConvertible {
  public var testDescription: String {
    switch self {
    case .idle: "idle"
    case .needsUnlock: "needsUnlock"
    case .serverWithoutTheNotes(let server): "serverWithoutTheNotes(\(server))"
    case .failed(let sentence): "failed(\(sentence.debugDescription))"
    case .retrying(let sentence): "retrying(\(sentence.debugDescription))"
    }
  }
}

/// An enum of a test's own around a value, as the app's ends and answers are around theirs. It is not private: Swift would
/// write the address that it was loaded at into the showings.
enum Holder<Value> {
  case holding(Value)
}

/// What comes of `value` in words by every way that Swift has, for it alone and for an enum, an optional and an array that
/// hold it.
public func everyShowing<Value>(of value: Value) -> [String] {
  func shown(_ one: some Any) -> [String] {
    var dumped = ""
    dump(one, to: &dumped)
    return ["\(one)", String(describing: one), String(reflecting: one), dumped]
  }
  return shown(value) + shown(Holder.holding(value)) + shown(Value?.some(value)) + shown([value])
}

/// What a value is made of that is to show none of it, and every spelling that would give it away.
public enum NeverShown {
  /// In small letters alone, so that no escape can hide it.
  public static let text = "tortoise"
  public static let bytes = Data(repeating: 235, count: 32)
  /// The text, and the bytes as numbers of a list, in hex, in capitals, and in Base64 from each of the three places in it
  /// that a byte can have.
  public static let spellings = [text, "235", "ebeb", "EBEB", "6+vr"]

  /// The showings of `value` that hold one of the spellings, or one of `others`.
  public static func shown<Value>(of value: Value, or others: [String] = []) -> [String] {
    everyShowing(of: value).filter { words in
      (spellings + others).contains { words.contains($0) }
    }
  }
}
