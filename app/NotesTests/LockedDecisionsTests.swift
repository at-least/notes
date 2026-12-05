// Unit tests for the locked-note flows' decisions: the lock press's route,
// the locked detail's layout, the launch's route, what each failure says
// and which failures refuse the password. Values alone — no api, no store,
// no keychain, no app launch.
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

    // MARK: the press

    @Test func anOpenCopyLocksAgainAtOnceWhateverTheSessionHolds() {
        #expect(LockedDecisions.lockRoute(noteIsOpen: true, verifiedPassword: nil) == .relock)
        #expect(LockedDecisions.lockRoute(noteIsOpen: true, verifiedPassword: "pw") == .relock)
    }

    @Test func aPlainNoteSealsWithTheVerifiedPasswordOrAsksForOne() {
        #expect(LockedDecisions.lockRoute(noteIsOpen: false, verifiedPassword: "pw") == .sealWithVerified("pw"))
        #expect(LockedDecisions.lockRoute(noteIsOpen: false, verifiedPassword: nil) == .sheet)
    }

    /// A seal in flight holds the button whichever note is selected.
    ///
    /// Its finish would otherwise clear a second press's working state.
    @Test func aSealInFlightHoldsTheLockButtonWhateverIsSelected() {
        #expect(LockedDecisions.takesLockPress(canLock: true, pressInFlight: false, sheetUp: false))
        #expect(!LockedDecisions.takesLockPress(canLock: true, pressInFlight: true, sheetUp: false))
        #expect(!LockedDecisions.takesLockPress(canLock: true, pressInFlight: false, sheetUp: true))
        #expect(!LockedDecisions.takesLockPress(canLock: false, pressInFlight: false, sheetUp: false))
    }

    // MARK: the locked detail

    @Test func theJustSealedStateShowsOnlyWhileTheSessionHoldsThePassword() {
        #expect(LockedDecisions.lockedDetailLayout(justSealed: true, hasVerifiedPassword: true) == .justSealed)
        #expect(LockedDecisions.lockedDetailLayout(justSealed: false, hasVerifiedPassword: true) == .opening)
        // A refused password drops the cache under the just-sealed detail:
        // the prompt comes back, with its sentence.
        #expect(LockedDecisions.lockedDetailLayout(justSealed: true, hasVerifiedPassword: false) == .prompt)
        #expect(LockedDecisions.lockedDetailLayout(justSealed: false, hasVerifiedPassword: false) == .prompt)
    }

    // MARK: the launch's route

    @Test func aKeyRoutesStraightToTheNotes() {
        #expect(LockedDecisions.launchRoute(keychain: .key(key), keyring: nil) == .ready)
        #expect(LockedDecisions.launchRoute(keychain: .key(key), keyring: .absent) == .ready)
    }

    @Test func noKeyAndAKeyringIsTheUnlockScreenForAFirstDevice() {
        #expect(
            LockedDecisions.launchRoute(keychain: .notFound, keyring: .present(keyring))
                == .unlock(prompt: .unlockFirstDevicePrompt, keyring: keyring))
    }

    @Test func noKeyAndNoKeyringIsSetupAndAFailedReadIsNoConnection() {
        #expect(LockedDecisions.launchRoute(keychain: .notFound, keyring: .absent) == .setup)
        #expect(LockedDecisions.launchRoute(keychain: .notFound, keyring: nil) == .noConnection)
    }

    /// A Keychain read that failed reaches the unlock screen with its own
    /// sentence, never the stale-key one.
    @Test func aKeychainReadThatFailedIsTheUnlockScreenWithItsOwnSentence() {
        #expect(
            LockedDecisions.launchRoute(keychain: .failed(errSecInteractionNotAllowed), keyring: .present(keyring))
                == .unlock(prompt: .unlockKeychainUnreadable, keyring: keyring))
        #expect(LockedDecisions.launchRoute(keychain: .failed(errSecInteractionNotAllowed), keyring: .absent) == .setup)
        #expect(
            LockedDecisions.launchRoute(keychain: .failed(errSecInteractionNotAllowed), keyring: nil) == .noConnection)
    }

    // MARK: what a failure says

    @Test func aRefusedKeyringIsThePasswordsSentenceAndAnUnreadableOneNamesTheRecord() {
        #expect(LockedDecisions.keyringFailure(NotesCrypto.Error.authenticationFailed, failed: .couldNotLock) == .wrongPassword)
        #expect(
            LockedDecisions.keyringFailure(NotesCrypto.Error.unsupportedBlobFormat, failed: .couldNotLock) == .keyringUnusable
        )
        let missingField = DecodingError.keyNotFound(KeyringKey.format, .init(codingPath: [], debugDescription: ""))
        #expect(LockedDecisions.keyringFailure(missingField, failed: .couldNotChangePassword) == .keyringUnusable)
        #expect(LockedDecisions.keyringFailure(NotesCrypto.Error.kdfFailed(-1), failed: .couldNotLock) == .couldNotLock)
    }

    /// A verified password refused is never a typing mistake.
    ///
    /// Nobody typed the session's verified password, so its refusal says the
    /// password changed on another device. The format errors keep their own
    /// sentences, whichever password was being checked.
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

    /// Only a transport failure says to connect: a server error is the
    /// task's own failure.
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
        #expect(LockedDecisions.openFailure(NotesCrypto.Error.authenticationFailed) == .wrongPassword)
        #expect(LockedDecisions.openFailure(NotesCrypto.Error.kdfFailed(-1)) == .wrongPassword)
    }

    // MARK: which failures refuse the password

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

    // MARK: the left notes' sentence

    @Test func theLeftNotesSentenceNamesOneRowByItsUpdatedTime() {
        let text = Message.changedLeftNotes([1_700_000_000_000]).text
        #expect(
            text.hasPrefix(
                "Notes changed the password. One locked note that changed while Notes was working still opens with your old password: the one updated "
            ),
            "\(text)")
        #expect(
            text.hasSuffix(". To move it to the new password, open it with the old password and copy its text into a new note."),
            "\(text)")
    }

    @Test func theLeftNotesSentenceNamesManyRowsOldestFirst() {
        let older = 1_700_000_000_000
        let text = Message.changedLeftNotes([older + 60_000, older]).text
        #expect(
            text.hasPrefix(
                "Notes changed the password. 2 locked notes that changed while Notes was working still open with your old password: the ones updated "
            ),
            "\(text)")
        let olderTime = Date(timeIntervalSince1970: Double(older) / 1000).formatted(date: .abbreviated, time: .shortened)
        let newerTime =
            Date(timeIntervalSince1970: Double(older + 60_000) / 1000).formatted(date: .abbreviated, time: .shortened)
        #expect(text.contains("\(olderTime), \(newerTime)."), "\(text)")
    }

    // MARK: an open copy

    @Test func aCopyIsCurrentOnlyWithTheStoreHoldingItsExactBlob() throws {
        let (blob, key) = try NotesCrypto.makeLockedNote(
            "secret", id: "0b79ec50-1111-4fbd-8654-4566a6b1a111", password: "pw 12345678")
        let copy = OpenCopy(key: key, text: "secret", blob: blob)
        #expect(copy.isCurrent(with: blob))
        #expect(!copy.isCurrent(with: blob + Data([0])))
        // A failed read closes the copy too.
        #expect(!copy.isCurrent(with: nil))
    }
}
