import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

/// The locked-note flows' decisions, as functions over values.
///
/// No store, no network, no clock and no model stand behind them, so each is
/// tested with values alone. A flow reads everything it needs, decides here,
/// then writes.
enum LockedDecisions {
    /// What one Lock press does, by what it finds.
    enum LockRoute: Equatable {
        /// The note is open in the session: it is sealed again at once.
        case relock
        /// A plain note and no verified password: the sheet asks for one.
        case sheet
        /// A plain note and a verified password: the seal runs with it,
        /// read once here so nothing can drop it between the press and the
        /// seal.
        case sealWithVerified(String)
    }

    /// Whether a Lock press is taken.
    ///
    /// The note is offered, and no seal is in flight or sheet up. A seal in
    /// flight holds the button whichever note is selected, so a press on a
    /// second note cannot run beside the first (its finish would otherwise
    /// clear the second's working state).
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

    /// What the selected sealed note's detail shows (PLAN "App": the
    /// just-sealed state shows only while the session holds the password it
    /// sealed under; without one the prompt is the only way in).
    enum LockedDetailLayout: Equatable {
        /// This session sealed the note and has not opened it: the label
        /// and an Unlock press, not the editor (user 2026-11-30).
        case justSealed
        /// The verified password opens the note on its own; the KDF is the
        /// wait.
        case opening
        case prompt
    }

    static func lockedDetailLayout(justSealed: Bool, hasVerifiedPassword: Bool) -> LockedDetailLayout {
        guard hasVerifiedPassword else { return .prompt }
        return justSealed ? .justSealed : .opening
    }

    /// Where the launch routes.
    enum LaunchRoute: Equatable {
        case ready
        /// The unlock screen with `prompt` against `keyring`.
        case unlock(prompt: Message, keyring: KeyringResponse)
        case setup
        case noConnection
    }

    /// The launch's route from the Keychain read and, when it gave no key,
    /// the server's keyring (nil: that read failed).
    ///
    /// A Keychain read that failed routes to the unlock screen like a device
    /// with no key does — the password, once the device can read the item
    /// again, saves the key as it does today — with its own sentence, and
    /// nothing deleted (user 2026-12-02).
    static func launchRoute(keychain: KeychainRead, keyring: KeyringState?) -> LaunchRoute {
        if case .key = keychain {
            return .ready
        }
        var prompt = Message.unlockFirstDevicePrompt
        if case .failed = keychain {
            prompt = .unlockKeychainUnreadable
        }
        return keyringRoute(keyring: keyring, prompt: prompt)
    }

    /// Where a device with no key goes, by the server's keyring (nil: that
    /// read failed): the one table the launch, the no-connection recheck,
    /// setup's recovery and the stale-key teardown all route through.
    ///
    /// The prompt is the unlock screen's standing one — the first device's,
    /// or the stale key's after a teardown.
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

    /// What a failure of the keyring's own check says: the task names its
    /// sentences for a keyring it cannot read and for anything else; the
    /// password's refusal is always the same sentence.
    static func keyringFailure(_ error: any Error, unusable: Message, failed: Message) -> Message {
        switch error {
        case NotesCrypto.Error.authenticationFailed:
            return .wrongPassword
        case NotesCrypto.Error.unsupportedBlobFormat, is DecodingError:
            return unusable
        default:
            return failed
        }
    }

    /// What a failed keyring read says: the unreachable sentence is for a
    /// transport failure alone, since only then is connecting the repair
    /// (user 2026-12-02, 6b-7); any other answer is the task's own failure.
    static func keyringReadFailure(_ error: any Error, unreachable: Message, failed: Message) -> Message {
        if error as? NotesAPIError == .network {
            return unreachable
        }
        return failed
    }

    /// What a failed open of a note's blob says.
    ///
    /// The format error is the one the user can act on, so it has its own
    /// sentence and keeps the typing; a wrong password, a moved blob,
    /// tampering and a failed KDF share the sentence that clears the field
    /// (user 2026-12-02, 6b-8).
    static func openFailure(_ error: any Error) -> Message {
        if error as? NotesCrypto.Error == .unsupportedBlobFormat {
            return .unlockNoteUnreadable
        }
        return .wrongPassword
    }
}
