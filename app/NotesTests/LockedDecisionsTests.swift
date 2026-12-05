import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import Security
import Testing

@testable import Notes_iOS

private enum KeyringKey: CodingKey {
    case format
}

@Suite
struct LockedDecisionsTests {
    private let key = SymmetricKey(data: Data((0..<32).map(UInt8.init)))
    private let keyring = KeyringResponse(version: 2, blob: Data([0x01]))

    @Test func anOpenCopyLocksAgainAtOnceWhateverTheSessionHolds() {
        #expect(LockedDecisions.lockRoute(noteIsOpen: true, verifiedPassword: nil) == .relock)
        #expect(LockedDecisions.lockRoute(noteIsOpen: true, verifiedPassword: "pw") == .relock)
    }

    @Test func aPlainNoteSealsWithTheVerifiedPasswordOrAsksForOne() {
        #expect(LockedDecisions.lockRoute(noteIsOpen: false, verifiedPassword: "pw") == .sealWithVerified("pw"))
        #expect(LockedDecisions.lockRoute(noteIsOpen: false, verifiedPassword: nil) == .sheet)
    }

    @Test func aSealInFlightHoldsTheLockButtonWhateverIsSelected() {
        #expect(LockedDecisions.takesLockPress(canLock: true, pressInFlight: false, sheetUp: false))
        #expect(!LockedDecisions.takesLockPress(canLock: true, pressInFlight: true, sheetUp: false))
        #expect(!LockedDecisions.takesLockPress(canLock: true, pressInFlight: false, sheetUp: true))
        #expect(!LockedDecisions.takesLockPress(canLock: false, pressInFlight: false, sheetUp: false))
    }

    @Test func aSwipeOnASealedNoteWithNoOpenCopySelectsItForItsUnlockAndNeverDeletes() {
        #expect(LockedDecisions.swipeAction(isLocked: true, isOpen: false) == .selectForUnlock)
    }

    @Test func aSwipeOnAPlainNoteOrAnOpenCopyDeletes() {
        #expect(LockedDecisions.swipeAction(isLocked: false, isOpen: false) == .delete)
        #expect(LockedDecisions.swipeAction(isLocked: true, isOpen: true) == .delete)
    }

    @Test func theJustSealedStateShowsOnlyWhileTheSessionHoldsThePassword() {
        #expect(LockedDecisions.lockedDetailLayout(justSealed: true, hasVerifiedPassword: true) == .justSealed)
        #expect(LockedDecisions.lockedDetailLayout(justSealed: false, hasVerifiedPassword: true) == .opening)
        #expect(LockedDecisions.lockedDetailLayout(justSealed: true, hasVerifiedPassword: false) == .prompt)
        #expect(LockedDecisions.lockedDetailLayout(justSealed: false, hasVerifiedPassword: false) == .prompt)
    }

    @Test func aKeyRoutesStraightToTheNotesWithNoKeyringRead() {
        #expect(LockedDecisions.keychainRoute(.key(key)) == .ready)
    }

    @Test func noKeyAsksTheServerWithTheFirstDevicesPrompt() {
        #expect(LockedDecisions.keychainRoute(.notFound) == .askServer(prompt: .unlockFirstDevicePrompt))
    }

    @Test func aKeychainReadThatFailedAsksTheServerWithItsOwnSentence() {
        #expect(
            LockedDecisions.keychainRoute(.failed(errSecInteractionNotAllowed))
                == .askServer(prompt: .unlockKeychainUnreadable))
    }

    @Test func theServersKeyringRoutesADeviceWithNoKeyUnderTheFirstStepsPrompt() {
        for prompt: Message in [.unlockFirstDevicePrompt, .unlockKeychainUnreadable] {
            #expect(
                LockedDecisions.keyringRoute(keyring: .present(keyring), prompt: prompt)
                    == .unlock(prompt: prompt, keyring: keyring))
            #expect(LockedDecisions.keyringRoute(keyring: .absent, prompt: prompt) == .setup)
            #expect(LockedDecisions.keyringRoute(keyring: nil, prompt: prompt) == .noConnection)
        }
    }

    @Test func aRefusedKeyringIsThePasswordsSentenceAndAnUnreadableOneNamesTheRecord() {
        #expect(LockedDecisions.keyringFailure(NotesCrypto.Error.authenticationFailed, failed: .couldNotLock) == .wrongPassword)
        #expect(
            LockedDecisions.keyringFailure(NotesCrypto.Error.unsupportedBlobFormat, failed: .couldNotLock) == .keyringUnusable
        )
        let missingField = DecodingError.keyNotFound(KeyringKey.format, .init(codingPath: [], debugDescription: ""))
        #expect(LockedDecisions.keyringFailure(missingField, failed: .couldNotChangePassword) == .keyringUnusable)
        #expect(LockedDecisions.keyringFailure(NotesCrypto.Error.kdfFailed(-1), failed: .couldNotLock) == .couldNotLock)
    }

    @Test func aVerifiedPasswordRefusedSaysThePasswordChangedElsewhereAndATypedOneIsAMistake() {
        #expect(LockedDecisions.passwordRefusal(of: .typed) == .wrongPassword)
        #expect(LockedDecisions.passwordRefusal(of: .verified) == .changedElsewhere)
        #expect(
            LockedDecisions.keyringFailure(
                NotesCrypto.Error.authenticationFailed, failed: .couldNotLock, password: .verified
            ) == .changedElsewhere)
        #expect(
            LockedDecisions.openFailure(NotesCrypto.Error.authenticationFailed, password: .verified) == .changedElsewhere)
        #expect(LockedDecisions.openFailure(NotesCrypto.Error.kdfFailed(-1), password: .verified) == .changedElsewhere)
        #expect(
            LockedDecisions.keyringFailure(
                NotesCrypto.Error.unsupportedBlobFormat, failed: .couldNotLock, password: .verified
            ) == .keyringUnusable)
        #expect(
            LockedDecisions.openFailure(NotesCrypto.Error.unsupportedBlobFormat, password: .verified)
                == .unlockNoteUnreadable)
    }

    @Test func onlyATransportFailureSaysToConnect() {
        #expect(
            LockedDecisions.keyringReadFailure(NotesAPIError.network, unreachable: .noConnectionToLock, failed: .couldNotLock)
                == .noConnectionToLock)
        #expect(
            LockedDecisions.keyringReadFailure(
                NotesAPIError.serverError(500), unreachable: .noConnectionToLock, failed: .couldNotLock
            ) == .couldNotLock)
        #expect(
            LockedDecisions.keyringReadFailure(
                NotesAPIError.badResponse, unreachable: .noConnection, failed: .couldNotChangePassword)
                == .couldNotChangePassword)
    }

    @Test func anUnknownFormatKeepsTheTypingAndEverythingElseIsThePasswordsSentence() {
        #expect(
            LockedDecisions.openFailure(NotesCrypto.Error.unsupportedBlobFormat, password: .typed) == .unlockNoteUnreadable)
        #expect(LockedDecisions.openFailure(NotesCrypto.Error.authenticationFailed, password: .typed) == .wrongPassword)
        #expect(LockedDecisions.openFailure(NotesCrypto.Error.kdfFailed(-1), password: .typed) == .wrongPassword)
    }

    @Test func onlyAWrongTypedPasswordEmptiesTheFieldItWasTypedIn() {
        #expect(Message.wrongPassword.clearsTypedPassword)
        for kept: Message in [
            .changedElsewhere, .noConnection, .noConnectionToLock, .noKeyringToLock, .noKeyringToChangePassword,
            .couldNotLock, .couldNotChangePassword, .couldNotSetUp, .keyringUnusable, .unlockNoteUnreadable,
            .changeNotFinished, .changedLeftNotes([1]),
        ] {
            #expect(!kept.clearsTypedPassword)
        }
    }

    @Test func aRefusedPasswordAndA409DropTheCacheAndNothingElseDoes() {
        #expect(Message.wrongPassword.refusesPassword)
        #expect(Message.changedElsewhere.refusesPassword)
        for kept: Message in [
            .noConnection, .noConnectionToLock, .noKeyringToLock, .couldNotLock, .keyringUnusable,
            .unlockNoteUnreadable, .changeNotFinished, .changedLeftNotes([1]),
        ] {
            #expect(!kept.refusesPassword)
        }
    }

    @Test func theLeftNotesSentenceNamesOneRowByItsUpdatedTime() {
        let text = Message.changedLeftNotes([1_700_000_000_000]).text
        #expect(
            text.hasPrefix(
                "Notes changed the password. One locked note still has the password it was locked with: the one updated "
            ),
            "\(text)")
        #expect(
            text.hasSuffix(". To move it to the new password, open it with that password and copy its text into a new note."),
            "\(text)")
    }

    @Test func theLeftNotesSentenceNamesManyRowsOldestFirst() {
        let older = 1_700_000_000_000
        let text = Message.changedLeftNotes([older + 60_000, older]).text
        #expect(
            text.hasPrefix(
                "Notes changed the password. 2 locked notes still have the password they were locked with: the ones updated "
            ),
            "\(text)")
        let olderTime = Date(timeIntervalSince1970: Double(older) / 1000).formatted(date: .abbreviated, time: .shortened)
        let newerTime =
            Date(timeIntervalSince1970: Double(older + 60_000) / 1000).formatted(date: .abbreviated, time: .shortened)
        #expect(
            text.hasSuffix(
                ": the ones updated \(olderTime), \(newerTime). To move them to the new password, open each with that password and copy its text into a new note."
            ),
            "\(text)")
    }

    @Test func aCopyIsCurrentOnlyWithTheStoreHoldingItsExactBlob() throws {
        let (blob, key) = try NotesCrypto.makeLockedNote(
            "secret", id: "0b79ec50-1111-4fbd-8654-4566a6b1a111", password: "pw 12345678")
        let copy = OpenCopy(key: key, text: "secret", blob: blob)
        #expect(copy.isCurrent(with: blob))
        #expect(!copy.isCurrent(with: blob + Data([0])))
        #expect(!copy.isCurrent(with: nil))
    }
}
