import Foundation

/// What a finished sync wants the app to know.
///
/// Only the displayed cases
/// survive: `.failed` carries the attention message, `.needsUnlock` asks for
/// the Keychain. A healthy or offline sync reports `.idle` — the app shows
/// nothing for either.
public enum SyncStatus: Equatable, Sendable {
    case idle
    case needsUnlock
    case failed(String)
}

/// The five failure messages, in one place; the wording is part of the
/// behavior and must not drift.
enum SyncMessages {
    /// The key could not be read; also the catch-all for an unexpected
    /// local failure.
    static let couldNotSync = "Notes couldn't sync. It will try again."
    /// A server problem or an unreadable response.
    static let serverProblem = "Notes couldn't sync. The server had a problem. It will try again."
    static let decryptFailed = "A note couldn't be decrypted."

    /// A note too large for the server; it names the way out, so it wins
    /// over `rejected` when both happened in one sync.
    static func tooLarge(_ title: String) -> String {
        "“\(title)” is too large to sync. Shorten it or split it."
    }

    /// A note the server rejected as malformed.
    static func rejected(_ title: String) -> String {
        "“\(title)” couldn't sync. It will try again."
    }
}
