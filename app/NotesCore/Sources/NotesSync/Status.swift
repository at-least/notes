import Foundation
import NotesAPI

/// What a finished sync wants the app to know.
///
/// Every case is one the app shows: `.failed` carries a message the user must act on or a sync that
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

/// What the master-key reader the app hands in throws when the Keychain
/// item cannot be read.
///
/// Not "no key", which routes as a new device, and never the item's
/// deletion. The sync turns it into its own end.
public enum KeychainReadFailure: Error {
    case keychainUnreadable
}

/// Why a sync ended early.
///
/// A step throws it; `Sync.run` turns it into the status.
enum SyncEnd: Error, Equatable {
    /// A transport failure: the device is offline, which is deliberately
    /// silent.
    case offline
    case serverProblem
    /// An encryption or a store write failed, or the server answered
    /// outside its contract.
    case cantSync
    /// No key here or no keyring on the server, or another key's: the app
    /// routes again from the server's keyring check.
    case needsUnlock
    /// The Keychain item could not be read (a status that says neither
    /// present nor absent). Not `.needsUnlock`: that one deletes the item,
    /// and a failed read says nothing about the key.
    case keychainUnreadable
    /// The keyring is there and does not parse. Not `.needsUnlock` either:
    /// the item is kept, since the key may well be the current one.
    case keyringUnusable
    /// A blob the key cannot open; the row is named by its arrival, since
    /// its title is inside the blob. The retry meets the same row, so the
    /// message promises none.
    case undecryptable(Int)

    /// The end of a sync whose master-key read threw `failure`: the reader
    /// says when the Keychain item cannot be read, and anything else it
    /// throws is retried.
    static func of(keyReadFailure failure: any Error) -> SyncEnd {
        if case KeychainReadFailure.keychainUnreadable = failure {
            return .keychainUnreadable
        }
        return .cantSync
    }

    /// The one mapping for every `NotesAPIError` the push does not handle
    /// per note (a 400 or a 413 on the keyring read or a changes page ends
    /// as a could-not-sync: the contract does not produce them).
    static func of(_ error: NotesAPIError) -> SyncEnd {
        switch error {
        case .network:
            return .offline
        case .serverError, .badResponse:
            return .serverProblem
        default:
            return .cantSync
        }
    }
}

/// The titles of the notes the push refused, the first of each kind; said
/// by the sync's status whether the pull ran, went offline or never came.
struct Refusals: Equatable {
    var tooLarge: String?
    var rejected: String?
}

extension SyncStatus {
    /// The status of a sync that ended by `end` (nil: it ran to its end)
    /// after a push that met `refusals`.
    ///
    /// An undecryptable row outranks a refusal: it stops every later sync.
    /// A refusal outranks offline: the silence of `idle` is for being
    /// offline, not for a note that will not sync until the user acts.
    init(end: SyncEnd?, refusals: Refusals, locale: Locale, calendar: Calendar) {
        switch end {
        case .undecryptable(let receivedAt):
            self = .failed(SyncMessages.undecryptable(receivedAt: receivedAt, locale: locale, calendar: calendar))
        case .needsUnlock:
            self = .needsUnlock
        case .keychainUnreadable:
            self = .failed(SyncMessages.keychainUnreadable)
        case .keyringUnusable:
            self = .failed(SyncMessages.keyringUnusable)
        case .serverProblem:
            self = .retrying(SyncMessages.serverProblem)
        case .cantSync:
            self = .retrying(SyncMessages.couldNotSync)
        case .offline, nil:
            // The too-large message wins over the rejected one: it tells the
            // user a way out.
            if let title = refusals.tooLarge {
                self = .failed(SyncMessages.tooLarge(title))
            } else if let title = refusals.rejected {
                self = .failed(SyncMessages.rejected(title))
            } else {
                self = .idle
            }
        }
    }
}

/// The failure messages, in one place.
enum SyncMessages {
    /// The Keychain item could not be read.
    ///
    /// The app's unlock screen says the same sentence
    /// (Message.unlockKeychainUnreadable): one state, one sentence, whichever
    /// screen meets it.
    static let keychainUnreadable = "Notes can't read its key in the Keychain. Unlock the device and try again."
    /// The server's keyring does not parse.
    ///
    /// The app's lock, unlock and change-password forms say the same sentence
    /// (Message.keyringUnusable).
    static let keyringUnusable =
        "The server's password record is damaged. Notes can't sync, lock, unlock or change a password until it is repaired."

    /// The catch-all for an unexpected local failure.
    static let couldNotSync = "Notes couldn't sync. It will try again."
    /// A server problem or an unreadable response.
    static let serverProblem = "Notes couldn't sync. The server had a problem. It will try again."
    /// A note the key cannot open stopped the sync on.
    ///
    /// The date is the relative style in the locale and the calendar given,
    /// whose zone is the device's; the clock is Foundation's own (its
    /// anchored style describes the anchor relative to the date, measured
    /// 2026-12-02, so it cannot stand in).
    static func undecryptable(receivedAt: Int, locale: Locale, calendar: Calendar) -> String {
        var style = Date.RelativeFormatStyle(presentation: .named)
        style.locale = locale
        style.calendar = calendar
        let date = Date(timeIntervalSince1970: Double(receivedAt) / 1000).formatted(style)
        return "A note received " + date + " couldn't be decrypted. Notes stopped syncing."
    }

    static func tooLarge(_ title: String) -> String {
        "“\(title)” is too large to sync. Shorten it or split it."
    }

    /// A note the server rejected as malformed: the retry meets the same
    /// refusal every sync, so the remedy names the copy instead.
    static func rejected(_ title: String) -> String {
        "“\(title)” couldn't sync. Copy its text into a new note."
    }
}
