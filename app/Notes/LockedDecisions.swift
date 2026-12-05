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
        /// and an Unlock press, not the editor.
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

    /// What a swipe on a list row does.
    enum SwipeAction: Equatable {
        /// The row is selected, so its detail's unlock prompt is the
        /// swipe's whole answer.
        case selectForUnlock
        case delete
    }

    /// What a swipe does to a row, by whether it is sealed and open.
    ///
    /// A sealed note with no copy open in the session is never deleted by a
    /// swipe: its plaintext is nowhere on the device, so one missed undo
    /// would lose it for good. An open copy's swipe deletes like any
    /// other's; the undo offer restores the row, blob and all.
    static func swipeAction(isLocked: Bool, isOpen: Bool) -> SwipeAction {
        isLocked && !isOpen ? .selectForUnlock : .delete
    }

    /// Where the launch routes.
    enum LaunchRoute: Equatable {
        case ready
        /// The unlock screen with `prompt` against `keyring`.
        case unlock(prompt: Message, keyring: KeyringResponse)
        case setup
        case noConnection
    }

    /// What the launch's Keychain read decides by itself.
    enum KeychainRoute: Equatable {
        /// The key decides nothing less than ready: the server's keyring is
        /// not read, and the sync checks it.
        case ready
        /// No key to go on: the server's keyring routes (`keyringRoute`),
        /// with `prompt` standing on the unlock screen.
        case askServer(prompt: Message)
    }

    /// The launch's first step, from the Keychain read alone.
    ///
    /// A Keychain read that failed asks the server like a device with no
    /// key does — the password, once the device can read the item again,
    /// saves the key as any unlock does — with its own sentence, and
    /// nothing deleted.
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

    /// Where the password a flow checks came from.
    enum PasswordSource: Equatable {
        /// Typed into the form that is checking it: its refusal may be a
        /// typing mistake.
        case typed
        /// The session's verified one, cached when the keyring or a note's
        /// blob last opened under it.
        case verified
    }

    /// What the refusal of a password says.
    ///
    /// Nobody typed the session's verified password, so its refusal is never
    /// a typing mistake: it opened the keyring or a blob a moment ago, and
    /// the password changed on another device since.
    static func passwordRefusal(of password: PasswordSource) -> Message {
        switch password {
        case .typed:
            return .wrongPassword
        case .verified:
            return .changedElsewhere
        }
    }

    /// What a failure of the keyring's own check says: the task names its
    /// sentence for anything but a keyring it cannot read and a password it
    /// refuses; the refusal's sentence is the password's source's.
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

    /// What a failed keyring read says: the unreachable sentence is for a
    /// transport failure alone, since only then is connecting the repair; any
    /// other answer is the task's own failure.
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
    /// tampering and a failed KDF share the password's refusal, which clears
    /// the typed field or names the changed password.
    static func openFailure(_ error: any Error, password: PasswordSource) -> Message {
        if error as? NotesCrypto.Error == .unsupportedBlobFormat {
            return .unlockNoteUnreadable
        }
        return passwordRefusal(of: password)
    }
}
