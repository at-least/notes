import Testing

@testable import Notes_iOS

// What a failed expectation says of the app's own values that show nothing of themselves anywhere else; NotesCore's are in
// ShownInTests.swift there.

extension Notes_iOS.Detail: Testing.CustomTestStringConvertible {
  public var testDescription: String {
    switch self {
    case .plain(let text): "plain(text: \(text.debugDescription))"
    case .copy(let text): "copy(text: \(text.debugDescription))"
    case .lockedLook(let line): "lockedLook(\(line))"
    case .opening(let line): "opening(\(line))"
    case .prompt(let line): "prompt(\(line))"
    }
  }
}

extension Notes_iOS.AttentionLine: Testing.CustomTestStringConvertible {
  public var testDescription: String {
    switch self {
    case .changedBeforeDelete: "changedBeforeDelete"
    case .serverWithoutTheNotes: "serverWithoutTheNotes"
    case .serverWithoutTheNotesAndChangeFailed(let why):
      "serverWithoutTheNotesAndChangeFailed(\(why))"
    case .changeFailed(let why): "changeFailed(\(why))"
    case .sync(let sentence, let needsAction):
      "sync(\(sentence.debugDescription), needsAction: \(needsAction))"
    case .storeFailure(let message): "storeFailure(\(message))"
    case .changeNotFinished: "changeNotFinished"
    case .leftNotes(let times): "leftNotes(updatedAt: \(times))"
    case .passwordChanged: "passwordChanged"
    case .undoOffer: "undoOffer"
    }
  }
}
