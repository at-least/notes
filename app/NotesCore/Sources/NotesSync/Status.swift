import Foundation

/// What a finished sync wants the app to know.
///
/// Only the displayed cases
/// survive: `.failed` carries a message the user must act on or a sync that
/// stopped, `.retrying` one the next sync heals on its own, and
/// `.needsUnlock` asks for the Keychain. A healthy or offline sync reports
/// `.idle` — the app shows nothing for either.
public enum SyncStatus: Equatable, Sendable {
    case idle
    case needsUnlock
    case failed(String)
    /// The sync ended early on the server or on itself, and the next
    /// trigger retries: nothing is lost and no action exists. The app
    /// shows the message without the error voice.
    case retrying(String)
}

/// The five failure messages, in one place.
enum SyncMessages {
    /// The key could not be read; also the catch-all for an unexpected
    /// local failure.
    static let couldNotSync = "Notes couldn't sync. It will try again."
    /// A server problem or an unreadable response.
    static let serverProblem = "Notes couldn't sync. The server had a problem. It will try again."
    /// A note the key cannot open stopped the sync on.
    ///
    /// The title is inside
    /// the blob, so the row is named by when it arrived. The retry meets
    /// the same row, so the message promises none.
    static func decryptFailed(receivedAt: Int) -> String {
        let date = Date(timeIntervalSince1970: Double(receivedAt) / 1000)
        return "Notes stopped syncing on a note received "
            + date.formatted(.relative(presentation: .named)) + ". That note couldn't be decrypted."
    }

    /// A note too large for the server.
    static func tooLarge(_ title: String) -> String {
        "“\(title)” is too large to sync. Shorten it or split it."
    }

    /// A note the server rejected as malformed: the retry meets the same
    /// refusal every sync, so the remedy names the copy instead.
    static func rejected(_ title: String) -> String {
        "“\(title)” couldn't sync. Copy its text into a new note."
    }
}
