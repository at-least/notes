import Foundation
import NotesAPI

public enum SyncStatus: Equatable, Sendable {
    case idle
    case needsUnlock
    case failed(String)
    case retrying(String)
}

public enum KeychainReadFailure: Error {
    case keychainUnreadable
}

enum SyncEnd: Error, Equatable {
    case offline
    case serverProblem
    case cantSync
    case needsUnlock
    /// Not `.needsUnlock`, on which the app deletes the Keychain item: a failed read says nothing about the key.
    case keychainUnreadable
    /// Not `.needsUnlock` either: the key may be the current one, so the item is kept.
    case keyringUnusable
    /// The row's arrival time: its title is inside the blob.
    case undecryptable(Int)

    static func of(keyReadFailure failure: any Error) -> SyncEnd {
        if case KeychainReadFailure.keychainUnreadable = failure {
            return .keychainUnreadable
        }
        return .cantSync
    }

    /// The push handles a note's own 400 and 413: one that reaches here is outside the contract.
    static func of(_ error: NotesAPIError) -> SyncEnd {
        switch error {
        case .network:
            return .offline
        case .serverError, .badResponse:
            return .serverProblem
        case .badRequest, .tooLarge:
            return .cantSync
        }
    }
}

struct Refusals: Equatable {
    var tooLargeTitle: String?
    var rejectedTitle: String?

    /// Nil for an error that is no note's own refusal: it ends the sync instead.
    ///
    /// Of two refused notes the first one sent is named.
    func refusing(_ error: NotesAPIError, title: String) -> Refusals? {
        switch error {
        case .tooLarge:
            var refused = self
            refused.tooLargeTitle = refused.tooLargeTitle ?? title
            return refused
        case .badRequest:
            var refused = self
            refused.rejectedTitle = refused.rejectedTitle ?? title
            return refused
        case .network, .serverError, .badResponse:
            return nil
        }
    }
}

extension SyncStatus {
    /// A refusal outranks offline: the silence of `.idle` is for being offline, not for a note that will not sync until
    /// the user acts.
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
            // Too large wins over rejected: its message tells the user a way out.
            if let title = refusals.tooLargeTitle {
                self = .failed(SyncMessages.tooLarge(title))
            } else if let title = refusals.rejectedTitle {
                self = .failed(SyncMessages.rejected(title))
            } else {
                self = .idle
            }
        }
    }
}

enum SyncMessages {
    /// The same sentence as the app's `Message.unlockKeychainUnreadable`.
    static let keychainUnreadable = "Notes can't read its key in the Keychain. Unlock the device and try again."
    /// The same sentence as the app's `Message.keyringUnusable`.
    static let keyringUnusable =
        "The server's password record is damaged. Notes can't sync, lock, unlock or change a password until it is repaired."

    static let couldNotSync = "Notes couldn't sync. It will try again."
    static let serverProblem = "Notes couldn't sync. The server had a problem. It will try again."
    /// The relative style reads Foundation's own clock: its anchored style describes the anchor relative to the date
    /// (measured 2026-12-02), so it cannot stand in.
    ///
    /// The style has no time zone of its own: a day's boundary is the calendar's.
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

    static func rejected(_ title: String) -> String {
        "“\(title)” couldn't sync. Copy its text into a new note."
    }
}
