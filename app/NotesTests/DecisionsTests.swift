import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import Security
import Testing

@testable import Notes_iOS

@Suite
struct DecisionsTests {
    private let key = SymmetricKey(data: Data((0..<32).map(UInt8.init)))
    private let keyring = KeyringResponse(version: 2, blob: Data([0x01]))

    @Test func anOpenCopyLocksAgainAtOnceWhateverTheSessionHolds() {
        #expect(Decisions.lockRoute(noteIsOpen: true, verifiedPassword: nil) == .relock)
        #expect(Decisions.lockRoute(noteIsOpen: true, verifiedPassword: "pw") == .relock)
    }

    @Test func aPlainNoteSealsWithTheVerifiedPasswordOrAsksForOne() {
        #expect(Decisions.lockRoute(noteIsOpen: false, verifiedPassword: "pw") == .sealWithVerified("pw"))
        #expect(Decisions.lockRoute(noteIsOpen: false, verifiedPassword: nil) == .sheet)
    }

    @Test func aSealInFlightOrASheetHoldsTheLockButtonWhateverIsSelectedAndAFailedPressDoesNot() {
        let free = [Seal?.none, .refused(noteID: "a", failure: .couldNotLock)].map {
            Decisions.takesLockPress(canLock: true, seal: $0)
        }
        #expect(free == [true, true])
        let held = [Seal.pressing(noteID: "a"), .sheet(noteID: "a")].map { Decisions.takesLockPress(canLock: true, seal: $0) }
        #expect(held == [false, false])
        #expect(Decisions.takesLockPress(canLock: false, seal: nil) == false)
    }

    @Test func theJustSealedStateShowsOnlyWhileTheSessionHoldsThePasswordAndNoOtherIsAskedFor() {
        #expect(
            Decisions.lockedDetailLayout(isJustSealed: true, hasVerifiedPassword: true, asksForPassword: false) == .justSealed
        )
        #expect(
            Decisions.lockedDetailLayout(isJustSealed: false, hasVerifiedPassword: true, asksForPassword: false) == .opening)
        #expect(
            Decisions.lockedDetailLayout(isJustSealed: true, hasVerifiedPassword: false, asksForPassword: false) == .prompt)
        #expect(
            Decisions.lockedDetailLayout(isJustSealed: false, hasVerifiedPassword: false, asksForPassword: false) == .prompt)
    }

    @Test func aNoteLockedWithAnotherPasswordAsksForItThoughTheSessionHoldsItsOwn() {
        #expect(
            Decisions.lockedDetailLayout(isJustSealed: false, hasVerifiedPassword: true, asksForPassword: true) == .prompt)
    }

    @Test func aKeyRoutesStraightToTheNotesWithNoKeyringRead() {
        #expect(Decisions.keychainRoute(.key(key)) == .ready)
    }

    @Test func noKeyAsksTheServerWithTheFirstDevicesPromptAndNoFailure() {
        #expect(Decisions.keychainRoute(.notFound) == .askServer(prompt: .unlockFirstDevicePrompt, failure: nil))
    }

    @Test func aKeychainReadThatFailedAsksForThePasswordAndKeepsItsSentenceForTheRedLine() {
        #expect(
            Decisions.keychainRoute(.failed(errSecInteractionNotAllowed))
                == .askServer(prompt: .unlockPasswordPrompt, failure: .unlockKeychainUnreadable))
    }

    @Test func theServersKeyringRoutesADeviceWithNoKeyUnderTheStandingPrompt() {
        for prompt: Message in [
            .unlockFirstDevicePrompt, .unlockKeychainUnreadable, .unlockPasswordPrompt, .changedElsewhere,
        ] {
            #expect(Decisions.keyringRoute(.present(keyring), prompt: prompt) == .unlock(prompt: prompt, keyring: keyring))
            #expect(Decisions.keyringRoute(.missing(.none), prompt: prompt) == .setup, "never set up, or wiped")
            #expect(Decisions.keyringRoute(.missing(.unreachable), prompt: prompt) == .noConnection)
            #expect(Decisions.keyringRoute(.missing(.sayingNothing), prompt: prompt) == .noConnection)
        }
    }

    @Test func aPresentKeyringCarriesTheLaunchsFailureIntoTheRedLine() {
        #expect(
            Decisions.keyringRoute(.present(keyring), prompt: .unlockPasswordPrompt, failure: .unlockKeychainUnreadable)
                == .unlock(prompt: .unlockPasswordPrompt, keyring: keyring, failure: .unlockKeychainUnreadable))
    }

    @Test func aRefusedKeyringIsThePasswordsSentenceAndAnUnreadableOneNamesTheRecord() {
        #expect(Decisions.keyringFailure(NotesCrypto.Error.authenticationFailed, failed: .couldNotLock) == .wrongPassword)
        #expect(
            Decisions.keyringFailure(NotesCrypto.Error.unsupportedBlobFormat, failed: .couldNotLock) == .keyringUnusable
        )
        #expect(Decisions.keyringFailure(NotesCrypto.Error.kdfFailed(-1), failed: .couldNotLock) == .couldNotLock)
    }

    let endsSaying: [(SealEnd, Message)] = [
        (.refused, .wrongPassword), (.unreachable, .noConnectionToLock), (.damaged, .keyringUnusable),
        (.failed, .couldNotLock),
    ]

    @Test func aSealEndsOnAReadOfTheRecordThatHoldsNone() {
        #expect(Decisions.sealEnd(.none) == .noRecord)
        #expect(Decisions.sealEnd(.unreachable) == .unreachable)
        #expect(Decisions.sealEnd(.sayingNothing) == .failed)
        #expect(Decisions.sealEnd(verificationFailed: NotesCrypto.Error.authenticationFailed) == .refused)
        #expect(Decisions.sealEnd(verificationFailed: NotesCrypto.Error.unsupportedBlobFormat) == .damaged)
        #expect(Decisions.sealEnd(verificationFailed: NotesCrypto.Error.kdfFailed(-1)) == .failed)
    }

    @Test func aTypedPasswordsRefusalIsSaidInTheSheetAndTheSessionsOnThePressOrInASheetOverItsNote() {
        for (end, message) in endsSaying {
            #expect(
                Decisions.sealLanding(end, of: "a", password: .typed("typed"), selectedID: "a") == .sheet(failure: message))
            #expect(
                Decisions.sealLanding(end, of: "a", password: .typed("typed"), selectedID: "b") == .sheet(failure: message))
            let said = end == .refused ? Message.changedElsewhere : message
            #expect(
                Decisions.sealLanding(end, of: "a", password: .session("session"), selectedID: "a")
                    == (end == .refused ? .sheet(failure: said) : .press(failure: said)))
            #expect(
                Decisions.sealLanding(end, of: "a", password: .session("session"), selectedID: "b")
                    == .press(failure: said), "no sheet opens over another note")
        }
    }

    @Test func aSealThatSealedFoundNothingOrFoundNoRecordEndsWithNoSentence() {
        for end: SealEnd in [.sealed, .gone, .noRecord] {
            #expect(Decisions.sealLanding(end, of: "a", password: .typed("typed"), selectedID: "a") == .ends)
            #expect(Decisions.sealLanding(end, of: "a", password: .session("session"), selectedID: "a") == .ends)
        }
    }

    @Test func onlyTheRecordsRefusalOfTheSessionsOwnPasswordDropsIt() {
        #expect(Decisions.dropsSessionPassword(.session("session"), recordRefused: true))
        #expect(!Decisions.dropsSessionPassword(.session("session"), recordRefused: false))
        #expect(
            !Decisions.dropsSessionPassword(.typed("typed"), recordRefused: true),
            "a wrong typed password refused the typed one alone")
    }

    @Test func aReadThatFailedForTransportAloneLeavesTheRecordUnreachableAndAnyOtherFailureSaysNothing() {
        #expect(Decisions.recordAnswer(readFailed: NotesAPIError.network) == .missing(.unreachable))
        #expect(Decisions.recordAnswer(readFailed: NotesAPIError.serverError(500)) == .missing(.sayingNothing))
        #expect(Decisions.recordAnswer(readFailed: NotesAPIError.badResponse) == .missing(.sayingNothing))
    }

    @Test func onlyARefusedKeyringSaysThePasswordIsStaleAndOnlyADamagedOneSaysItIsUnusable() {
        #expect(Decisions.keyringCheck(unwrapFailed: NotesCrypto.Error.authenticationFailed) == .refuses)
        #expect(
            Decisions.keyringCheck(unwrapFailed: NotesCrypto.Error.unsupportedBlobFormat) == .unusable)
        #expect(Decisions.keyringCheck(unwrapFailed: NotesCrypto.Error.kdfFailed(-1)) == .unknown)
    }

    @Test func aKeyringPutThatFailedForTransportAloneSaysToConnectOnceTheReadSaysNothingLanded() {
        for putError in [NotesAPIError.network, NotesAPIError.serverError(500), NotesAPIError.badResponse] {
            #expect(Decisions.lostPutFailure(putError: putError, keyring: .opens) == nil, "the PUT was taken")
            for keyring: Decisions.KeyringCheck in [.refuses, .unusable, .unreachable, .unknown] {
                #expect(
                    Decisions.lostPutFailure(putError: putError, keyring: keyring)
                        == (putError == .network ? .noConnection : .couldNotChangePassword))
            }
        }
    }

    @Test func anUnknownFormatKeepsTheTypingAndEverythingElseRefusesThePassword() {
        #expect(Decisions.openEnd(refusedBy: NotesCrypto.Error.unsupportedBlobFormat) == .unreadable)
        #expect(Decisions.openEnd(refusedBy: NotesCrypto.Error.authenticationFailed) == .wrongPassword)
        #expect(Decisions.openEnd(refusedBy: NotesCrypto.Error.kdfFailed(-1)) == .wrongPassword)
    }

    @Test(arguments: [
        (OpenEnd.opened, nil as Message?), (.moved, .couldNotUnlock), (.gone, nil), (.unreadable, .unlockNoteUnreadable),
        (.rowUnreadable, .couldNotUnlock), (.wrongPassword, .wrongPassword),
        (.unconfirmed(.noConnection), .noConnection),
    ])
    func anOpenThatKeptNoCopySaysItsOwnEndOrNothing(end: OpenEnd, sentence: Message?) {
        #expect(end.sentence == sentence)
    }

    @Test func aRefusalOfTheSessionsPasswordAsksForThePasswordTheNoteWasLockedWith() {
        #expect(OpenEnd.refused.sentence == .lockedWithAnotherPassword)
        #expect(OpenEnd.refused.asksForAnotherPassword)
        #expect(!OpenEnd.wrongPassword.asksForAnotherPassword)
    }

    @Test(arguments: [
        (Decisions.KeyringCheck.opens, OpenEnd.refused), (.refuses, .wrongPassword),
        (.unknown, .unconfirmed(.couldNotUnlock)), (.unusable, .unconfirmed(.keyringUnusable)),
        (.unreachable, .unconfirmed(.noConnection)),
    ])
    func aTypedPasswordTheNoteRefusesIsIncorrectOnlyWhenTheKeyringRefusesItToo(
        check: Decisions.KeyringCheck, end: OpenEnd
    ) {
        #expect(Decisions.typedOpenRefusal(keyring: check) == end)
    }

    @Test func aChangeEndsOnAReadOfTheRecordThatHoldsNone() {
        #expect(Decisions.changeEnd(.none) == .noRecord)
        #expect(Decisions.changeEnd(.unreachable) == .failed(.noConnection))
        #expect(Decisions.changeEnd(.sayingNothing) == .failed(.couldNotChangePassword))
    }

    @Test(arguments: [
        (ChangeEnd.finished, true), (.noRecord, true), (.beaten, false), (.failed(.wrongPassword), false),
    ])
    func onlyAChangeThatFinishedOrFoundNoRecordClosesTheForm(end: ChangeEnd, closes: Bool) {
        #expect(end.closesForm == closes)
    }

    @Test(arguments: [
        (Change.running, ChangeEnd.finished, nil as Change?), (.running, .noRecord, nil),
        (.running, .failed(.wrongPassword), .failed(.wrongPassword)), (.running, .beaten, .failed(.changedElsewhere)),
        (.failed(.wrongPassword), .finished, nil),
    ])
    func aRunningChangeEndsAsItsEndSays(change: Change, end: ChangeEnd, expected: Change?) {
        #expect(change.ending(end) == expected)
    }

    @Test(arguments: [
        (Change.failed(.wrongPassword), false, nil as Change?), (.failed(.wrongPassword), true, .failed(.wrongPassword)),
        (.running, false, .running),
    ])
    func onlyAFailedChangeIsHeardSolelyByAFormThatStands(change: Change, formShown: Bool, expected: Change?) {
        #expect(change.heard(formShown: formShown) == expected)
    }

    @Test func theDetailOfALockedRowStartsFreshOrKeepsWhatStandsAndTheSessionOpensWhatItDidNotSealOrRelock() {
        #expect(
            Decisions.detailSetup(
                lockedNoteID: nil, hasCopy: false, standing: nil, isSealedHere: false, hasPassword: true, isOpening: false)
                == Decisions.DetailSetup(state: nil, startsOpen: false))
        let open = Decisions.detailSetup(
            lockedNoteID: "a", hasCopy: true, standing: nil, isSealedHere: false, hasPassword: true, isOpening: false)
        #expect(open == Decisions.DetailSetup(state: nil, startsOpen: false), "an open copy gets the editor")
        #expect(
            Decisions.detailSetup(
                lockedNoteID: "a", hasCopy: false, standing: nil, isSealedHere: false, hasPassword: true, isOpening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "a"), startsOpen: true))
        #expect(
            Decisions.detailSetup(
                lockedNoteID: "a", hasCopy: false, standing: nil, isSealedHere: false, hasPassword: false, isOpening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "a"), startsOpen: false))
        #expect(
            Decisions.detailSetup(
                lockedNoteID: "a", hasCopy: false, standing: nil, isSealedHere: true, hasPassword: true, isOpening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "a"), startsOpen: false), "sealed here")
        #expect(
            Decisions.detailSetup(
                lockedNoteID: "a", hasCopy: false, standing: nil, isSealedHere: false, hasPassword: true, isOpening: true)
                == Decisions.DetailSetup(state: LockedState(noteID: "a"), startsOpen: false), "already opening")
        #expect(
            Decisions.detailSetup(
                lockedNoteID: "a", hasCopy: false, standing: LockedState(noteID: "a", isRelocked: true), isSealedHere: false,
                hasPassword: true, isOpening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "a", isRelocked: true), startsOpen: false), "relocked")
        #expect(
            Decisions.detailSetup(
                lockedNoteID: "b", hasCopy: false, standing: LockedState(noteID: "a", isRelocked: true), isSealedHere: false,
                hasPassword: true, isOpening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "b"), startsOpen: true),
            "the relock's look dies with its selection"
        )
    }

    @Test func theLockedStateOfAnEarlierSpellStandsAgainOnlyForTheSameLockedRow() {
        let earlier = LockedState(noteID: "a", failure: .couldNotUnlock)
        #expect(
            Decisions.detailSetup(
                lockedNoteID: "a", hasCopy: false, standing: earlier, isSealedHere: false, hasPassword: true, isOpening: false)
                == Decisions.DetailSetup(state: earlier, startsOpen: false), "kept with its sentence, and not opened again")
        #expect(
            Decisions.detailSetup(
                lockedNoteID: "b", hasCopy: false, standing: earlier, isSealedHere: false, hasPassword: true, isOpening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "b"), startsOpen: true), "another row starts fresh")
        #expect(
            Decisions.detailSetup(
                lockedNoteID: "a", hasCopy: false, standing: LockedState(noteID: "a", failure: nil, asksForPassword: true),
                isSealedHere: false, hasPassword: true, isOpening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "a", failure: nil, asksForPassword: true), startsOpen: false))
    }

    @Test(arguments: [
        (StoreRefusal.edit, Message.couldNotEdit), (.create, .couldNotCreate), (.delete, .couldNotDelete),
        (.undo, .couldNotUndo), (.read, .couldNotRead),
    ])
    func aStoreRefusalsSentenceFollowsItsKind(refusal: StoreRefusal, message: Message) {
        #expect(refusal.message == message)
    }

    @Test(arguments: [
        (StoreRefusal.edit, "a" as String?, true), (.edit, nil, true), (.read, "a", true), (.read, nil, false),
        (.create, "a", false), (.create, nil, false), (.delete, "a", false), (.delete, nil, false), (.undo, "a", false),
        (.undo, nil, false),
    ])
    func aStoreRefusalStandsUnderTheNoteForAnEditOrAReadWithANoteOpen(refusal: StoreRefusal, selectedID: String?, stands: Bool) {
        #expect(refusal.standsUnderNote(selectedID: selectedID) == stands)
    }
    @Test func aSetupThatLostTheRaceUnlocksWithTheTypedPasswordOverARecordThatStands() {
        #expect(Decisions.setupConflictRecovery(after: .present(keyring)) == .unlockWithTypedPassword(keyring))
    }

    @Test func aSetupThatLostTheRaceRechecksTheServerOverNoRecordAndOverAFailedRead() {
        #expect(Decisions.setupConflictRecovery(after: .missing(.none)) == .recheckServer)
        #expect(Decisions.setupConflictRecovery(after: .missing(.unreachable)) == .recheckServer)
        #expect(Decisions.setupConflictRecovery(after: .missing(.sayingNothing)) == .recheckServer)
    }

    @Test(arguments: [
        ("b", ["a", "b", "c"], "b" as String?, "c"), ("a", ["a", "b", "c"], "a", "b"), ("c", ["a", "b", "c"], "c", "b"),
        ("a", ["a"], "a", nil), ("x", ["x", "y"], "x", "y"), ("b", ["a", "b", "c"], nil, nil),
        ("b", ["a", "b", "c"], "a", nil),
    ])
    func deletingTheSelectedNoteSelectsTheNoteNowAtItsPlace(
        deleted: String, visible: [String], selected: String?, expected: String?
    ) {
        #expect(Decisions.selectionAfterDelete(deletedID: deleted, in: visible, selectedID: selected) == expected)
    }

    @Test func onlyAPasswordTheNoteOrTheKeyringRefusedEmptiesTheFieldItWasTypedIn() {
        #expect(Message.wrongPassword.clearsTypedPassword)
        #expect(Message.lockedWithAnotherPassword.clearsTypedPassword)
        for kept: Message in [
            .changedElsewhere, .noConnection, .noConnectionToLock, .couldNotLock, .couldNotChangePassword,
            .couldNotSetUp, .keyringUnusable, .unlockNoteUnreadable, .changeNotFinished,
            .unlockKeychainUnreadable, .unlockPasswordPrompt, .couldNotUnlock, .changedLeftNotes(updatedAt: [1]),
        ] {
            #expect(!kept.clearsTypedPassword)
        }
    }

    private func lastEdited(_ ms: Int) -> String {
        Note.relativeDate(of: ms, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent)
    }

    @Test func theLeftNotesSentenceNamesOneRowByTheDateItsRowShows() {
        let edited = 1_700_000_000_000
        #expect(
            Message.changedLeftNotes(updatedAt: [edited]).text
                == "Notes changed the password. One locked note still has the password it was locked with: the one last "
                + "edited \(lastEdited(edited)). To move it to the new password, open it with that password.")
    }

    @Test func theLeftNotesSentenceNamesManyRowsOldestFirst() {
        let older = 1_700_000_000_000
        let newer = older + 86_400_000 * 40
        #expect(
            Message.changedLeftNotes(updatedAt: [newer, older]).text
                == "Notes changed the password. 2 locked notes still have the password they were locked with: the ones "
                + "last edited \(lastEdited(older)), \(lastEdited(newer)). To move them to the new password, open each "
                + "with that password.")
    }

    @Test(arguments: [
        (SyncStatus.idle, nil as Message?, false, [] as [Int], false, nil as AttentionLine?),
        (.needsUnlock, nil, false, [], false, nil),
        (.failed("stopped"), .couldNotDelete, true, [], true, .sync("stopped", needsAction: true)),
        (.retrying("later"), .couldNotDelete, true, [], true, .sync("later", needsAction: false)),
        (.idle, .couldNotUndo, true, [], true, .storeFailure(.couldNotUndo)),
        (.needsUnlock, .couldNotCreate, false, [], false, .storeFailure(.couldNotCreate)),
        (.idle, .couldNotDelete, false, [7], false, .storeFailure(.couldNotDelete)),
        (.failed("stopped"), nil, true, [7], false, .sync("stopped", needsAction: true)),
        (.retrying("later"), nil, false, [7], false, .sync("later", needsAction: false)),
        (.idle, nil, true, [7], true, .changeNotFinished),
        (.idle, nil, false, [7], true, .leftNotes(updatedAt: [7])),
        (.idle, nil, false, [7], false, .leftNotes(updatedAt: [7])),
        (.idle, nil, false, [], true, .undoOffer),
    ])
    func theAttentionLineShowsTheSyncThenTheRefusalThenTheKeptCommitThenTheLeftNotesThenTheOffer(
        status: SyncStatus, refusal: Message?, keptCommit: Bool, left: [Int], offered: Bool, expected: AttentionLine?
    ) {
        #expect(
            AttentionLine(
                status: status, listFailure: refusal, changeNotFinished: keptCommit, leftNotesUpdatedAt: left,
                isUndoOffered: offered) == expected)
    }

    @Test func theErrorVoiceIsForASyncThatNeedsActionARefusalAndALeftNotesSentence() {
        #expect(AttentionLine.sync("stopped", needsAction: true).isError)
        #expect(AttentionLine.storeFailure(.couldNotRead).isError)
        #expect(AttentionLine.leftNotes(updatedAt: [7]).isError)
        #expect(!AttentionLine.sync("later", needsAction: false).isError)
        #expect(!AttentionLine.changeNotFinished.isError, "a kept commit lands with no action of the user's")
        #expect(!AttentionLine.undoOffer.isError)
    }

    @Test func aCopyIsCurrentOnlyWithTheStoreHoldingItsExactBlob() throws {
        let (blob, key) = try NotesCrypto.makeLockedNote(
            "secret", id: "0b79ec50-1111-4fbd-8654-4566a6b1a111", password: "pw 12345678")
        let copy = OpenCopy(key: key, text: "secret", blob: blob)
        #expect(copy.isCurrent(with: blob))
        #expect(!copy.isCurrent(with: blob + Data([0])))
        #expect(!copy.isCurrent(with: nil))
    }

    @Test func theChangePasswordPaneHoldsTheFormOnlyWhileTheNotesScreenStands() {
        #expect(Decisions.changePasswordPane(.ready) == .form)
        #expect(Decisions.changePasswordPane(.setup) == .unavailable(.changePasswordNeedsSetup))
        #expect(Decisions.changePasswordPane(.noConnection) == .unavailable(.changePasswordNeedsConnection))
        for phase: Phase in [.checking, .unlock(keyring)] {
            #expect(Decisions.changePasswordPane(phase) == .unavailable(.changePasswordNeedsUnlock))
        }
    }

    @Test func theLockButtonOfAnOpenLockedNoteShowsItOpenAndAPlainNotesShowsItShut() {
        #expect(Decisions.lockToolbarGlyph(noteIsLocked: true) == "lock.open")
        #expect(Decisions.lockToolbarGlyph(noteIsLocked: false) == "lock")
    }

    @Test func everyRowsSecondLineStartsWithItsDateAndGoesOnWithTheNotesSecondLine() {
        let edited = 1_700_000_000_000
        let date = lastEdited(edited)
        #expect(
            Decisions.rowLines(text: "Plans\n**Hike** with Sam", updatedAt: edited, isLocked: false)
                == .init(title: "Plans", isLocked: false, date: date, preview: "Hike with Sam"))
        #expect(
            Decisions.rowLines(text: "Plans", updatedAt: edited, isLocked: false)
                == .init(title: "Plans", isLocked: false, date: date, preview: nil))
    }

    @Test func aLockedRowSaysLockedNoteOverItsGlyphAndDate() {
        let edited = 1_700_000_000_000
        #expect(
            Decisions.rowLines(text: nil, updatedAt: edited, isLocked: true)
                == .init(title: "Locked Note", isLocked: true, date: lastEdited(edited), preview: nil))
    }
}
