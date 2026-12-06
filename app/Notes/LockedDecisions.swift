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

    /// One seal runs at a time on any note; a press that failed leaves the button free.
    static func takesLockPress(canLock: Bool, seal: Seal?) -> Bool {
        switch seal {
        case .pressing, .sheet:
            return false
        case .refused, nil:
            return canLock
        }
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

    enum KeyringCheck: Equatable {
        case opens
        case refuses
        case unusable
        case unreachable
        case unknown
    }

    static func keyringFailure(_ error: any Error, failed: Message) -> Message {
        switch keyringCheck(unwrapFailed: error) {
        case .refuses:
            return .wrongPassword
        case .unusable:
            return .keyringUnusable
        case .opens, .unreachable, .unknown:
            return failed
        }
    }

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

    /// A request that failed for transport alone leaves the server out of reach; any other failure says nothing about it.
    static func serverOutOfReach(after error: any Error) -> Bool {
        error as? NotesAPIError == .network
    }

    /// A read of the record that failed: the server is out of reach, or the answer said nothing.
    static func recordAnswer(readFailed error: any Error) -> RecordAnswer {
        .missing(serverOutOfReach(after: error) ? .unreachable : .sayingNothing)
    }

    /// A lost PUT's answer is settled by one read: a record that opens under the new password took it, and otherwise
    /// the sentence is the connection's or the server's, by the PUT's own failure.
    static func lostPutFailure(putError error: any Error, keyring: KeyringCheck) -> Message? {
        if keyring == .opens {
            return nil
        }
        return serverOutOfReach(after: error) ? .noConnection : .couldNotChangePassword
    }

    /// A read of the record that holds none ends the seal.
    static func sealEnd(_ answer: MissingRecord) -> SealEnd {
        switch answer {
        case .none:
            return .noRecord
        case .unreachable:
            return .unreachable
        case .sayingNothing:
            return .failed
        }
    }

    static func sealEnd(verificationFailed error: any Error) -> SealEnd {
        switch keyringCheck(unwrapFailed: error) {
        case .refuses:
            return .refused
        case .unusable:
            return .damaged
        case .opens, .unreachable, .unknown:
            return .failed
        }
    }

    static func sealLanding(
        _ end: SealEnd, of noteID: String, password: KeyPassword, selectedID: String?
    ) -> SealLanding {
        let failure: Message
        switch end {
        case .sealed, .gone, .noRecord:
            return .ends
        case .refused:
            guard case .session = password else {
                return .sheet(failure: .wrongPassword)
            }
            guard selectedID == noteID else {
                return .press(failure: .changedElsewhere)
            }
            return .sheet(failure: .changedElsewhere)
        case .unreachable:
            failure = .noConnectionToLock
        case .damaged:
            failure = .keyringUnusable
        case .failed:
            failure = .couldNotLock
        }
        switch password {
        case .typed:
            return .sheet(failure: failure)
        case .session:
            return .press(failure: failure)
        }
    }

    /// Only the record's refusal of the session's own password ends it: a password typed into a form refused the
    /// typed one alone.
    static func dropsTheSessionPassword(_ password: KeyPassword, recordRefused: Bool) -> Bool {
        if case .session = password {
            return recordRefused
        }
        return false
    }

    /// A note's blob refused a typed password: only a format this build does not read has a repair of its own.
    static func openEnd(refusedBy error: any Error) -> OpenEnd {
        error as? NotesCrypto.Error == .unsupportedBlobFormat ? .unreadable : .wrongPassword
    }

    /// A read of the record that holds none ends the change.
    static func changeEnd(_ answer: MissingRecord) -> ChangeEnd {
        switch answer {
        case .none:
            return .noRecord
        case .unreachable:
            return .failed(.noConnection)
        case .sayingNothing:
            return .failed(.couldNotChangePassword)
        }
    }
}

/// The password a seal or an open runs with, and who gave it.
enum KeyPassword: Equatable {
    case typed(String)
    case session(String)

    var text: String {
        switch self {
        case .typed(let password), .session(let password):
            return password
        }
    }
}

/// The server's answer to one read of its password record: the record, or why none came.
enum RecordAnswer: Equatable {
    case present(KeyringResponse)
    case missing(MissingRecord)

    /// As the launch route's read gives it: a read that failed is no answer.
    var keyring: KeyringState? {
        switch self {
        case .present(let keyring):
            return .present(keyring)
        case .missing(.none):
            return .absent
        case .missing:
            return nil
        }
    }
}

/// Why a read of the record holds none.
enum MissingRecord: Equatable {
    /// Never set up, or wiped.
    case none
    case unreachable
    /// A server error, a malformed answer.
    case sayingNothing
}

enum Detail {
    struct Decision: Equatable {
        var state: LockedState?
        var startsOpen: Bool
    }

    static func decide(
        lockedRow: String?, hasCopy: Bool, standing: LockedState?, sealedHere: Bool, hasPassword: Bool, opening: Bool
    ) -> Decision {
        guard let lockedRow, !hasCopy else { return Decision(state: nil, startsOpen: false) }
        let state: LockedState
        if let standing, standing.noteID == lockedRow {
            state = standing
        } else {
            state = LockedState(noteID: lockedRow)
        }
        let startsOpen =
            state.failure == nil && !state.asksForPassword && !state.relocked && hasPassword && !sealedHere && !opening
        return Decision(state: state, startsOpen: startsOpen)
    }
}
