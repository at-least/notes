import Foundation
import NotesAPI
import NotesCrypto
import NotesSync

/// What the app decides from values alone: nothing is read, nothing is written.
enum Decisions {
    enum LockRoute: Equatable {
        case relock
        case sheet
        /// The password is read at the press, so nothing can drop it between the press and the seal.
        case sealWithVerified(String)
    }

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
        isJustSealed: Bool, hasVerifiedPassword: Bool, asksForPassword: Bool
    ) -> LockedDetailLayout {
        guard hasVerifiedPassword, !asksForPassword else { return .prompt }
        return isJustSealed ? .justSealed : .opening
    }

    struct DetailSetup: Equatable {
        var state: LockedState?
        var startsOpen: Bool
    }

    static func detailSetup(
        lockedNoteID: String?, hasCopy: Bool, standing: LockedState?, isSealedHere: Bool, hasPassword: Bool, isOpening: Bool
    ) -> DetailSetup {
        guard let lockedNoteID, !hasCopy else { return DetailSetup(state: nil, startsOpen: false) }
        let state: LockedState
        if let standing, standing.noteID == lockedNoteID {
            state = standing
        } else {
            state = LockedState(noteID: lockedNoteID)
        }
        let startsOpen =
            state.failure == nil && !state.asksForPassword && !state.isRelocked && hasPassword && !isSealedHere && !isOpening
        return DetailSetup(state: state, startsOpen: startsOpen)
    }

    enum LaunchRoute: Equatable {
        case ready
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

    static func keyringRoute(_ answer: RecordAnswer, prompt: Message, failure: Message? = nil) -> LaunchRoute {
        switch answer {
        case .present(let keyring):
            return .unlock(prompt: prompt, keyring: keyring, failure: failure)
        case .missing(.none):
            return .setup
        case .missing:
            return .noConnection
        }
    }

    enum SetupConflictRecovery: Equatable {
        case unlockWithTypedPassword(KeyringResponse)
        case recheckServer
    }

    static func setupConflictRecovery(after answer: RecordAnswer) -> SetupConflictRecovery {
        if case .present(let existing) = answer {
            return .unlockWithTypedPassword(existing)
        }
        return .recheckServer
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

    /// Only a keyring that refuses the typed password too calls it incorrect: one it could not check may be the
    /// account's, and its field keeps the typing.
    static func typedOpenRefusal(keyring: KeyringCheck) -> OpenEnd {
        switch keyring {
        case .opens:
            return .refused
        case .refuses:
            return .wrongPassword
        case .unreachable:
            return .unconfirmed(.noConnection)
        case .unusable:
            return .unconfirmed(.keyringUnusable)
        case .unknown:
            return .unconfirmed(.couldNotUnlock)
        }
    }

    static func keyringCheck(unwrapFailed error: any Error) -> KeyringCheck {
        switch error {
        case NotesCrypto.Error.authenticationFailed:
            return .refuses
        case NotesCrypto.Error.unsupportedBlobFormat:
            return .unusable
        default:
            return .unknown
        }
    }

    /// A request that failed for transport alone leaves the server out of reach; any other failure says nothing about it.
    static func serverOutOfReach(after error: any Error) -> Bool {
        error as? NotesAPIError == .network
    }

    static func recordAnswer(readFailed error: any Error) -> RecordAnswer {
        .missing(serverOutOfReach(after: error) ? .unreachable : .sayingNothing)
    }

    static func lostPutFailure(putError error: any Error, keyring: KeyringCheck) -> Message? {
        if keyring == .opens {
            return nil
        }
        return serverOutOfReach(after: error) ? .noConnection : .couldNotChangePassword
    }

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

    static func dropsSessionPassword(_ password: KeyPassword, recordRefused: Bool) -> Bool {
        if case .session = password {
            return recordRefused
        }
        return false
    }

    static func openEnd(refusedBy error: any Error) -> OpenEnd {
        error as? NotesCrypto.Error == .unsupportedBlobFormat ? .unreadable : .wrongPassword
    }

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

    enum ChangePasswordPane: Equatable {
        case form
        case unavailable(Message)
    }

    static func changePasswordPane(_ phase: Phase) -> ChangePasswordPane {
        switch phase {
        case .ready:
            return .form
        case .setup:
            return .unavailable(.changePasswordNeedsSetup)
        case .noConnection:
            return .unavailable(.changePasswordNeedsConnection)
        case .checking, .unlock:
            return .unavailable(.changePasswordNeedsUnlock)
        }
    }

    /// The button shows the note's state: an open locked note shows its lock open, and the press shuts it.
    static func lockToolbarGlyph(noteIsLocked: Bool) -> String {
        noteIsLocked ? "lock.open" : "lock"
    }

    struct RowLines: Equatable {
        let title: String
        let isLocked: Bool
        let date: String
        let preview: String?
    }

    static func rowLines(text: String?, updatedAt: Int, isLocked: Bool) -> RowLines {
        let date = Note.relativeDate(of: updatedAt, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent)
        if isLocked {
            return RowLines(title: Message.lockedNote.text, isLocked: true, date: date, preview: nil)
        }
        let lines = text?.split(whereSeparator: \.isNewline) ?? []
        let second = lines.count > 1 ? InlineMarkdown.plain(line: lines[1].trimmingCharacters(in: .whitespaces)) : ""
        return RowLines(title: Note.title(of: text), isLocked: false, date: date, preview: second.isEmpty ? nil : second)
    }

    static func selectionAfterDelete(deletedID: String, in visible: [String], selectedID: String?) -> String? {
        guard selectedID == deletedID else { return nil }
        let remaining = visible.filter { $0 != deletedID }
        guard !remaining.isEmpty else { return nil }
        let index = visible.firstIndex { $0 == deletedID } ?? 0
        return remaining[min(index, remaining.count - 1)]
    }
}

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

enum RecordAnswer: Equatable {
    case present(KeyringResponse)
    case missing(MissingRecord)
}

enum MissingRecord: Equatable {
    case none
    case unreachable
    case sayingNothing
}
