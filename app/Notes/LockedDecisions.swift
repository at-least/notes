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

    static func lockedDetailLayout(justSealed: Bool, hasVerifiedPassword: Bool) -> LockedDetailLayout {
        guard hasVerifiedPassword else { return .prompt }
        return justSealed ? .justSealed : .opening
    }

    enum SwipeAction: Equatable {
        case selectForUnlock
        case delete
    }

    /// A sealed note with no open copy is not deleted by a swipe: its plaintext is nowhere on the device, so one
    /// missed undo would lose it for good.
    static func swipeAction(isLocked: Bool, isOpen: Bool) -> SwipeAction {
        isLocked && !isOpen ? .selectForUnlock : .delete
    }

    enum LaunchRoute: Equatable {
        case ready
        case unlock(prompt: Message, keyring: KeyringResponse)
        case setup
        case noConnection
    }

    enum KeychainRoute: Equatable {
        case ready
        case askServer(prompt: Message)
    }

    static func keychainRoute(_ read: KeychainRead) -> KeychainRoute {
        switch read {
        case .key:
            return .ready
        case .notFound:
            return .askServer(prompt: .unlockFirstDevicePrompt)
        case .failed:
            return .askServer(prompt: .unlockKeychainUnreadable)
        }
    }

    static func keyringRoute(keyring: KeyringState?, prompt: Message) -> LaunchRoute {
        switch keyring {
        case .present(let keyring):
            return .unlock(prompt: prompt, keyring: keyring)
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

    /// The verified password opened the keyring or a blob this session, so its refusal means the password changed
    /// on another device.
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
        switch error {
        case NotesCrypto.Error.authenticationFailed:
            return passwordRefusal(of: password)
        case NotesCrypto.Error.unsupportedBlobFormat, is DecodingError:
            return .keyringUnusable
        default:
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
    static func openFailure(_ error: any Error, password: PasswordSource) -> Message {
        if error as? NotesCrypto.Error == .unsupportedBlobFormat {
            return .unlockNoteUnreadable
        }
        return passwordRefusal(of: password)
    }
}
