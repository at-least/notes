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
        let free = [Seal?.none, .refused("a", .couldNotLock)].map { Decisions.takesLockPress(canLock: true, seal: $0) }
        #expect(free == [true, true])
        let held = [Seal.pressing("a"), .sheet("a")].map { Decisions.takesLockPress(canLock: true, seal: $0) }
        #expect(held == [false, false])
        #expect(Decisions.takesLockPress(canLock: false, seal: nil) == false)
    }

    @Test func theJustSealedStateShowsOnlyWhileTheSessionHoldsThePasswordAndNoOtherIsAskedFor() {
        #expect(
            Decisions.lockedDetailLayout(justSealed: true, hasVerifiedPassword: true, asksForPassword: false) == .justSealed
        )
        #expect(
            Decisions.lockedDetailLayout(justSealed: false, hasVerifiedPassword: true, asksForPassword: false) == .opening)
        #expect(
            Decisions.lockedDetailLayout(justSealed: true, hasVerifiedPassword: false, asksForPassword: false) == .prompt)
        #expect(
            Decisions.lockedDetailLayout(justSealed: false, hasVerifiedPassword: false, asksForPassword: false) == .prompt)
    }

    @Test func aNoteLockedWithAnotherPasswordAsksForItThoughTheSessionHoldsItsOwn() {
        #expect(
            Decisions.lockedDetailLayout(justSealed: false, hasVerifiedPassword: true, asksForPassword: true) == .prompt)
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
        #expect(Message.unlockPasswordPrompt.text == "Enter your password.")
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
        let missingField = DecodingError.keyNotFound(KeyringKey.format, .init(codingPath: [], debugDescription: ""))
        #expect(Decisions.keyringFailure(missingField, failed: .couldNotChangePassword) == .keyringUnusable)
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
        let missingField = DecodingError.keyNotFound(KeyringKey.format, .init(codingPath: [], debugDescription: ""))
        #expect(Decisions.sealEnd(verificationFailed: missingField) == .damaged)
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
        #expect(Decisions.dropsTheSessionPassword(.session("session"), recordRefused: true))
        #expect(!Decisions.dropsTheSessionPassword(.session("session"), recordRefused: false))
        #expect(
            !Decisions.dropsTheSessionPassword(.typed("typed"), recordRefused: true),
            "a wrong typed password refused the typed one alone")
    }

    @Test func aBlobRefusingTheSessionPasswordSaysTheNoteIsTheOddOneWhileTheKeyringStillOpens() {
        #expect(Decisions.verifiedOpenFailure(keyring: .opens) == .lockedWithAnotherPassword)
    }

    @Test func aBlobRefusingTheSessionPasswordSaysThePasswordChangedWhenTheKeyringRefusesItAlone() {
        #expect(Decisions.verifiedOpenFailure(keyring: .refuses) == .changedElsewhere)
    }

    @Test func aBlobRefusingTheSessionPasswordSaysTheNoteWasNotUnlockedWhenTheKeyringSaysNothing() {
        #expect(Decisions.verifiedOpenFailure(keyring: .unknown) == .couldNotUnlock)
    }

    @Test func aBlobRefusingTheSessionPasswordSaysWhatIsWrongWithTheKeyringWhenSomethingIs() {
        #expect(Decisions.verifiedOpenFailure(keyring: .unusable) == .keyringUnusable)
        #expect(Decisions.verifiedOpenFailure(keyring: .unreachable) == .noConnection)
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
        let missingField = DecodingError.keyNotFound(KeyringKey.format, .init(codingPath: [], debugDescription: ""))
        #expect(Decisions.keyringCheck(unwrapFailed: missingField) == .unusable)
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

    @Test func anOpensSentenceFollowsWhoGaveThePasswordAndTheRecordsCheck() {
        for end: OpenEnd in [.opened, .moved, .gone] {
            #expect(end.sentence == nil)
        }
        #expect(OpenEnd.unreadable.sentence == .unlockNoteUnreadable)
        #expect(OpenEnd.rowUnreadable.sentence == .couldNotUnlock)
        #expect(OpenEnd.wrongPassword.sentence == .wrongPassword)
        for (check, message): (Decisions.KeyringCheck, Message) in [
            (.opens, .lockedWithAnotherPassword), (.refuses, .changedElsewhere), (.unknown, .couldNotUnlock),
            (.unusable, .keyringUnusable), (.unreachable, .noConnection),
        ] {
            #expect(OpenEnd.refused(check).sentence == message)
            #expect(OpenEnd.refused(check).asksForAnotherPassword == (check == .opens))
        }
    }

    @Test func aChangeEndsOnAReadOfTheRecordThatHoldsNone() {
        #expect(Decisions.changeEnd(.none) == .noRecord)
        #expect(Decisions.changeEnd(.unreachable) == .failed(.noConnection))
        #expect(Decisions.changeEnd(.sayingNothing) == .failed(.couldNotChangePassword))
    }

    @Test func onlyAFinishedChangeOrOneThatFoundNoRecordClosesTheForm() {
        let commit = KeptCommit(current: "old", new: "new", notes: [])
        #expect(ChangeEnd.finished.closesForm && ChangeEnd.noRecord.closesForm)
        #expect(
            !(ChangeEnd.commitRefused(commit).closesForm || ChangeEnd.beaten.closesForm
                || ChangeEnd.failed(.wrongPassword).closesForm))
    }

    @Test func aFailedChangeIsHeardOnlyByAFormThatStandsAndAKeptCommitOutlivesTheFormsClosing() {
        let commit = KeptCommit(current: "old", new: "new", notes: [])
        let running = Change.running(nil)
        #expect(running.ending(.finished) == nil && running.ending(.noRecord) == nil)
        #expect(running.ending(.failed(.wrongPassword)) == .failed(.wrongPassword))
        #expect(running.ending(.beaten) == .failed(.changedElsewhere))
        #expect(running.ending(.commitRefused(commit)) == .keptCommit(commit))
        #expect(Change.running(commit).ending(.commitRefused(commit)) == .keptCommit(commit))
        #expect(Change.running(commit).ending(.finished) == nil)

        #expect(Change.failed(.wrongPassword).heard(formShown: false) == nil)
        #expect(Change.failed(.wrongPassword).heard(formShown: true) == .failed(.wrongPassword))
        #expect(Change.keptCommit(commit).heard(formShown: false) == .keptCommit(commit))
        #expect(Change.running(nil).heard(formShown: false) == Change.running(nil))
    }

    @Test func theChangeFormReadsOneWorkingStateOneFailureAndOneKeptCommit() {
        let commit = KeptCommit(current: "old", new: "new", notes: [])
        #expect(Change.running(nil).keptCommit == nil && Change.running(nil).failure == nil)
        #expect(Change.running(commit).keptCommit == commit)
        #expect(Change.running(commit).failure == .changeNotFinished)
        #expect(Change.keptCommit(commit).keptCommit == commit && Change.keptCommit(commit).failure == .changeNotFinished)
        #expect(Change.failed(.wrongPassword).keptCommit == nil && Change.failed(.wrongPassword).failure == .wrongPassword)
    }

    @Test func theDetailOfALockedRowStartsFreshOrKeepsWhatStandsAndTheSessionOpensWhatItDidNotSealOrRelock() {
        #expect(
            Decisions.detailSetup(
                lockedRow: nil, hasCopy: false, standing: nil, sealedHere: false, hasPassword: true, opening: false)
                == Decisions.DetailSetup(state: nil, startsOpen: false))
        let open = Decisions.detailSetup(
            lockedRow: "a", hasCopy: true, standing: nil, sealedHere: false, hasPassword: true, opening: false)
        #expect(open == Decisions.DetailSetup(state: nil, startsOpen: false), "an open copy gets the editor")
        #expect(
            Decisions.detailSetup(
                lockedRow: "a", hasCopy: false, standing: nil, sealedHere: false, hasPassword: true, opening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "a"), startsOpen: true))
        #expect(
            Decisions.detailSetup(
                lockedRow: "a", hasCopy: false, standing: nil, sealedHere: false, hasPassword: false, opening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "a"), startsOpen: false))
        #expect(
            Decisions.detailSetup(
                lockedRow: "a", hasCopy: false, standing: nil, sealedHere: true, hasPassword: true, opening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "a"), startsOpen: false), "sealed here")
        #expect(
            Decisions.detailSetup(
                lockedRow: "a", hasCopy: false, standing: nil, sealedHere: false, hasPassword: true, opening: true)
                == Decisions.DetailSetup(state: LockedState(noteID: "a"), startsOpen: false), "already opening")
        #expect(
            Decisions.detailSetup(
                lockedRow: "a", hasCopy: false, standing: LockedState(noteID: "a", relocked: true), sealedHere: false,
                hasPassword: true, opening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "a", relocked: true), startsOpen: false), "relocked")
        #expect(
            Decisions.detailSetup(
                lockedRow: "b", hasCopy: false, standing: LockedState(noteID: "a", relocked: true), sealedHere: false,
                hasPassword: true, opening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "b"), startsOpen: true),
            "the relock's look dies with its selection"
        )
    }

    @Test func theLockedStateOfAnEarlierSpellStandsAgainOnlyForTheSameLockedRow() {
        let earlier = LockedState(noteID: "a", failure: .couldNotUnlock)
        #expect(
            Decisions.detailSetup(
                lockedRow: "a", hasCopy: false, standing: earlier, sealedHere: false, hasPassword: true, opening: false)
                == Decisions.DetailSetup(state: earlier, startsOpen: false), "kept with its sentence, and not opened again")
        #expect(
            Decisions.detailSetup(
                lockedRow: "b", hasCopy: false, standing: earlier, sealedHere: false, hasPassword: true, opening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "b"), startsOpen: true), "another row starts fresh")
        #expect(
            Decisions.detailSetup(
                lockedRow: "a", hasCopy: false, standing: LockedState(noteID: "a", failure: nil, asksForPassword: true),
                sealedHere: false, hasPassword: true, opening: false)
                == Decisions.DetailSetup(state: LockedState(noteID: "a", failure: nil, asksForPassword: true), startsOpen: false))
    }

    @Test func aStoreRefusalsSentenceAndPlaceFollowItsKind() {
        #expect(StoreRefusal.edit.message == .couldNotEdit && StoreRefusal.create.message == .couldNotCreate)
        #expect(StoreRefusal.delete.message == .couldNotDelete && StoreRefusal.undo.message == .couldNotUndo)
        #expect(StoreRefusal.read.message == .couldNotRead)
        #expect(StoreRefusal.edit.standsUnderNote(selectedID: "a") && StoreRefusal.edit.standsUnderNote(selectedID: nil))
        #expect(StoreRefusal.read.standsUnderNote(selectedID: "a"))
        #expect(!StoreRefusal.read.standsUnderNote(selectedID: nil), "with no note open it stands in the attention line")
        for kind: StoreRefusal in [.create, .delete, .undo] {
            #expect(!kind.standsUnderNote(selectedID: "a") && !kind.standsUnderNote(selectedID: nil))
        }
    }

    @Test func aSetupThatLostTheRaceUnlocksWithTheTypedPasswordOverARecordThatStands() {
        #expect(Decisions.setupConflictRecovery(after: .present(keyring)) == .unlockWithTypedPassword(keyring))
    }

    @Test func aSetupThatLostTheRaceRechecksTheServerOverNoRecordAndOverAFailedRead() {
        #expect(Decisions.setupConflictRecovery(after: .missing(.none)) == .recheckServer)
        #expect(Decisions.setupConflictRecovery(after: .missing(.unreachable)) == .recheckServer)
        #expect(Decisions.setupConflictRecovery(after: .missing(.sayingNothing)) == .recheckServer)
    }

    @Test func aDeletedSelectedNoteHandsTheSelectionToTheNoteAtItsPosition() {
        #expect(Decisions.selectionAfterDelete(deletedID: "b", in: ["a", "b", "c"], selectedID: "b") == "c")
        #expect(Decisions.selectionAfterDelete(deletedID: "a", in: ["a", "b", "c"], selectedID: "a") == "b")
    }

    @Test func theLastDeletedNoteHandsTheSelectionToTheNewLast() {
        #expect(Decisions.selectionAfterDelete(deletedID: "c", in: ["a", "b", "c"], selectedID: "c") == "b")
    }

    @Test func theOnlyNoteLeavesNothingSelected() {
        #expect(Decisions.selectionAfterDelete(deletedID: "a", in: ["a"], selectedID: "a") == nil)
    }

    @Test func aDeletedNoteThatWasNotTheSelectionMovesNothing() {
        #expect(Decisions.selectionAfterDelete(deletedID: "b", in: ["a", "b", "c"], selectedID: "a") == nil)
        #expect(Decisions.selectionAfterDelete(deletedID: "b", in: ["a", "b", "c"], selectedID: nil) == nil)
    }

    @Test func theRuleReadsTheListAsTheSearchLeftIt() {
        #expect(Decisions.selectionAfterDelete(deletedID: "x", in: ["x", "y"], selectedID: "x") == "y")
    }

    @Test func onlyAWrongTypedPasswordEmptiesTheFieldItWasTypedIn() {
        #expect(Message.wrongPassword.clearsTypedPassword)
        for kept: Message in [
            .changedElsewhere, .noConnection, .noConnectionToLock, .couldNotLock, .couldNotChangePassword,
            .couldNotSetUp, .keyringUnusable, .unlockNoteUnreadable, .changeNotFinished, .lockedWithAnotherPassword,
            .unlockKeychainUnreadable, .unlockPasswordPrompt, .couldNotUnlock, .changedLeftNotes(updatedAt: [1]),
        ] {
            #expect(!kept.clearsTypedPassword)
        }
    }

    @Test func theLeftNotesSentenceNamesOneRowByItsUpdatedTime() {
        let text = Message.changedLeftNotes(updatedAt: [1_700_000_000_000]).text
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
        let text = Message.changedLeftNotes(updatedAt: [older + 60_000, older]).text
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

    @Test func aHealthySyncNoRefusalAndNoOfferShowNoRow() {
        #expect(AttentionLine.first(status: .idle, listFailure: nil, leftNotesUpdatedAt: [], undoOffered: false) == nil)
        #expect(AttentionLine.first(status: .needsUnlock, listFailure: nil, leftNotesUpdatedAt: [], undoOffered: false) == nil)
    }

    @Test func theSyncsSentenceStandsOverARefusalAndTheUndoOffer() {
        #expect(
            AttentionLine.first(
                status: .failed("stopped"), listFailure: .couldNotDelete, leftNotesUpdatedAt: [], undoOffered: true)
                == .sync("stopped", needsAction: true))
        #expect(
            AttentionLine.first(
                status: .retrying("later"), listFailure: .couldNotDelete, leftNotesUpdatedAt: [], undoOffered: true)
                == .sync("later", needsAction: false))
    }

    @Test func aRefusalTheListOwnsStandsOverTheUndoOffer() {
        #expect(
            AttentionLine.first(status: .idle, listFailure: .couldNotUndo, leftNotesUpdatedAt: [], undoOffered: true)
                == .storeFailure(.couldNotUndo))
        #expect(
            AttentionLine.first(status: .needsUnlock, listFailure: .couldNotCreate, leftNotesUpdatedAt: [], undoOffered: false)
                == .storeFailure(.couldNotCreate))
    }

    @Test func theUndoOfferSaysItsOwnSentenceWhenNothingElseStands() {
        #expect(AttentionLine.first(status: .idle, listFailure: nil, leftNotesUpdatedAt: [], undoOffered: true) == .undoOffer)
    }

    @Test func aLeftNotesSentenceYieldsToASyncMessageAndARefusalAndStandsOverTheUndoOffer() {
        #expect(
            AttentionLine.first(status: .idle, listFailure: nil, leftNotesUpdatedAt: [7], undoOffered: false)
                == .leftNotes(updatedAt: [7]))
        #expect(
            AttentionLine.first(status: .failed("stopped"), listFailure: nil, leftNotesUpdatedAt: [7], undoOffered: false)
                == .sync("stopped", needsAction: true))
        #expect(
            AttentionLine.first(status: .retrying("later"), listFailure: nil, leftNotesUpdatedAt: [7], undoOffered: false)
                == .sync("later", needsAction: false))
        #expect(
            AttentionLine.first(status: .idle, listFailure: .couldNotDelete, leftNotesUpdatedAt: [7], undoOffered: false)
                == .storeFailure(.couldNotDelete))
        #expect(
            AttentionLine.first(status: .idle, listFailure: nil, leftNotesUpdatedAt: [7], undoOffered: true)
                == .leftNotes(updatedAt: [7]))
    }

    @Test func theErrorVoiceIsForASyncThatNeedsActionARefusalAndALeftNotesSentence() {
        #expect(AttentionLine.sync("stopped", needsAction: true).isError)
        #expect(AttentionLine.storeFailure(.couldNotRead).isError)
        #expect(AttentionLine.leftNotes(updatedAt: [7]).isError)
        #expect(!AttentionLine.sync("later", needsAction: false).isError)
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
}
