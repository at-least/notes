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
    case needsUnlock(UnlockCause)
    case keychainUnreadable
    case keyringUnusable
    case undecryptable(id: String, version: Int, editedAt: Int)

    static func of(_ error: NotesAPIError) -> SyncEnd {
        switch error {
        case .network:
            return .offline
        case .serverError, .badResponse:
            return .serverProblem
        case .badRequest, .tooLarge, .cancelled:
            return .cantSync
        }
    }
}

enum UnlockCause: Equatable {
    case noKeyOnDevice
    case noKeyringOnServer
    case keyringOfAnotherKey
}

struct Refusals: Equatable {
    var tooLargeTitle: String?
    var rejectedTitle: String?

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
        case .network, .serverError, .badResponse, .cancelled:
            return nil
        }
    }
}

extension SyncStatus {
    init(end: SyncEnd?, refusals: Refusals, locale: Locale, calendar: Calendar) {
        switch end {
        case .undecryptable(_, _, let editedAt):
            self = .failed(SyncMessages.undecryptable(editedAt: editedAt, locale: locale, calendar: calendar))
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
    static let keychainUnreadable = "Notes can't read its key in the Keychain. Unlock the device and try again."
    static let keyringUnusable =
        "The server's password record is damaged. Notes can't sync, lock, unlock or change a password until it is repaired."

    static let couldNotSync = "Notes couldn't sync. It will try again."
    static let serverProblem = "Notes couldn't sync. The server had a problem. It will try again."
    /// The relative style reads Foundation's own clock: its anchored style describes the anchor relative to the date
    /// (measured 2026-12-02), so it cannot stand in.
    static func undecryptable(editedAt: Int, locale: Locale, calendar: Calendar) -> String {
        var style = Date.RelativeFormatStyle(presentation: .named)
        style.locale = locale
        style.calendar = calendar
        let date = Date(timeIntervalSince1970: Double(editedAt) / 1000).formatted(style)
        return "A note last edited " + date + " couldn't be decrypted. Notes stopped syncing."
    }

    static func tooLarge(_ title: String) -> String {
        "“\(title)” is too large to sync. Shorten it or split it."
    }

    static func rejected(_ title: String) -> String {
        "“\(title)” couldn't sync. Copy its text into a new note."
    }
}
