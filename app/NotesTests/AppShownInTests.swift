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
    case .leftNotes(let left): "leftNotes(\(left))"
    case .passwordChanged: "passwordChanged"
    case .undoOffer: "undoOffer"
    }
  }
}

extension Notes_iOS.Decisions.RowLines: Testing.CustomTestStringConvertible {
  public var testDescription: String {
    "RowLines(title: \(title.debugDescription), isLocked: \(isLocked), date: \(date.debugDescription), preview: \(preview?.debugDescription ?? "nil"))"
  }
}

extension Notes_iOS.PasswordEdit: Testing.CustomTestStringConvertible {
  public var testDescription: String {
    switch self {
    case .keep: "keep"
    case .set(let password): "set(\(String(describingForTest: password)))"
    case .adopt(let password): "adopt(\(String(describingForTest: password)))"
    case .drop: "drop"
    case .stale(let password): "stale(\(String(describingForTest: password)))"
    }
  }
}

extension Notes_iOS.OpenEnd: Testing.CustomTestStringConvertible {
  public var testDescription: String {
    switch self {
    case .refused(let password):
      "refused(adopting: \(password.map { String(describingForTest: $0) } ?? "nil"))"
    case .unconfirmed(let message): "unconfirmed(\(message))"
    case .opened, .moved, .lockedHere, .gone, .unreadable, .rowUnreadable, .wrongPassword:
      "\(nameInTheLog)"
    }
  }
}
