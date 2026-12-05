import Foundation
import NotesAPI
import NotesCrypto

enum LockedDecisions {
    enum LockRoute: Equatable {
        case relock
        case sheet
        /// The password is read at the press, so nothing can drop it between the press and the seal.
        case sealWithVerified(String)
    }

    /// A seal in flight refuses a press on any note: its finish would clear a second press's working state.
    static func takesLockPress(canLock: Bool, pressInFlight: Bool, sheetUp: Bool) -> Bool {
        canLock && !pressInFlight && !sheetUp
    }

    static func lockRoute(noteIsOpen: Bool, verifiedPassword: String?) -> LockRoute {
        if noteIsOpen {
            return .relock
        }
        if let verifiedPassword {
            return .sealWithVerified(verifiedPassword)
        }
        return .sheet
    }

    enum LockedDetailLayout: Equatable {
        case justSealed
        case opening
        case prompt
    }

    static func lockedDetailLayout(
        justSealed: Bool, hasVerifiedPassword: Bool, asksForPassword: Bool
    ) -> LockedDetailLayout {
        guard hasVerifiedPassword, !asksForPassword else { return .prompt }
        return justSealed ? .justSealed : .opening
    }

    enum LaunchRoute: Equatable {
        case ready
        /// `failure` stands in the unlock screen's red line until a typed password replaces it.
        case unlock(prompt: Message, keyring: KeyringResponse, failure: Message? = nil)
        case setup
        case noConnection
    }

    enum KeychainRoute: Equatable {
        case ready
        case askServer(prompt: Message, failure: Message?)
    }

    static func keychainRoute(_ read: KeychainRead) -> KeychainRoute {
        switch read {
        case .key:
            return .ready
        case .notFound:
            return .askServer(prompt: .unlockFirstDevicePrompt, failure: nil)
        case .failed:
            return .askServer(prompt: .unlockPasswordPrompt, failure: .unlockKeychainUnreadable)
        }
    }

    static func keyringRoute(keyring: KeyringState?, prompt: Message, failure: Message? = nil) -> LaunchRoute {
        switch keyring {
        case .present(let keyring):
            return .unlock(prompt: prompt, keyring: keyring, failure: failure)
        case .absent:
            return .setup
        case nil:
            return .noConnection
        }
    }

    enum PasswordSource: Equatable {
        case typed
        case verified
    }

    enum KeyringCheck: Equatable {
        case opens
        case refuses
        case unusable
        case unreachable
        case unknown
    }

    /// The verified password opened the keyring or a blob this session, so a seal's refusal of it means the password
    /// changed on another device.
    static func passwordRefusal(of password: PasswordSource) -> Message {
        switch password {
        case .typed:
            return .wrongPassword
        case .verified:
            return .changedElsewhere
        }
    }

    static func keyringFailure(
        _ error: any Error, failed: Message, password: PasswordSource = .typed
    ) -> Message {
        switch keyringCheck(unwrapFailed: error) {
        case .refuses:
            return passwordRefusal(of: password)
        case .unusable:
            return .keyringUnusable
        case .opens, .unreachable, .unknown:
            return failed
        }
    }

    static func keyringReadFailure(_ error: any Error, unreachable: Message, failed: Message) -> Message {
        if error as? NotesAPIError == .network {
            return unreachable
        }
        return failed
    }

    /// A moved blob, tampering and a failed KDF share the wrong password's sentence; only the format error has a
    /// repair of its own.
    static func blobFailure(_ error: any Error) -> Message {
        if error as? NotesCrypto.Error == .unsupportedBlobFormat {
            return .unlockNoteUnreadable
        }
        return .wrongPassword
    }

    /// A note's blob refused the password the session holds: the keyring decides which of the two is the odd one.
    ///
    /// A read that says nothing (a 500, a bad response, no keyring, a failed KDF) refuses no password.
    static func verifiedOpenFailure(keyring: KeyringCheck) -> Message {
        switch keyring {
        case .opens:
            return .lockedWithAnotherPassword
        case .refuses:
            return .changedElsewhere
        case .unknown:
            return .couldNotUnlock
        case .unusable:
            return .keyringUnusable
        case .unreachable:
            return .noConnection
        }
    }

    static func keyringCheck(readFailed error: any Error) -> KeyringCheck {
        error as? NotesAPIError == .network ? .unreachable : .unknown
    }

    static func keyringCheck(unwrapFailed error: any Error) -> KeyringCheck {
        switch error {
        case NotesCrypto.Error.authenticationFailed:
            return .refuses
        case NotesCrypto.Error.unsupportedBlobFormat, is DecodingError:
            return .unusable
        default:
            return .unknown
        }
    }
}
