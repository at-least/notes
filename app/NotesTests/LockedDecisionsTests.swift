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

    @Test func aSealInFlightOrASheetHoldsTheLockButtonWhateverIsSelectedAndAFailedPressDoesNot() {
        let free = [Seal?.none, .refused("a", .couldNotLock)].map { LockedDecisions.takesLockPress(canLock: true, seal: $0) }
        #expect(free == [true, true])
        let held = [Seal.pressing("a"), .sheet("a")].map { LockedDecisions.takesLockPress(canLock: true, seal: $0) }
        #expect(held == [false, false])
        #expect(LockedDecisions.takesLockPress(canLock: false, seal: nil) == false)
    }

    @Test func theJustSealedStateShowsOnlyWhileTheSessionHoldsThePasswordAndNoOtherIsAskedFor() {
        #expect(
            LockedDecisions.lockedDetailLayout(justSealed: true, hasVerifiedPassword: true, asksForPassword: false) == .justSealed
        )
        #expect(
            LockedDecisions.lockedDetailLayout(justSealed: false, hasVerifiedPassword: true, asksForPassword: false) == .opening)
        #expect(
            LockedDecisions.lockedDetailLayout(justSealed: true, hasVerifiedPassword: false, asksForPassword: false) == .prompt)
        #expect(
            LockedDecisions.lockedDetailLayout(justSealed: false, hasVerifiedPassword: false, asksForPassword: false) == .prompt)
    }

    @Test func aNoteLockedWithAnotherPasswordAsksForItThoughTheSessionHoldsItsOwn() {
        #expect(
            LockedDecisions.lockedDetailLayout(justSealed: false, hasVerifiedPassword: true, asksForPassword: true) == .prompt)
    }

    @Test func aKeyRoutesStraightToTheNotesWithNoKeyringRead() {
        #expect(LockedDecisions.keychainRoute(.key(key)) == .ready)
    }

    @Test func noKeyAsksTheServerWithTheFirstDevicesPromptAndNoFailure() {
        #expect(LockedDecisions.keychainRoute(.notFound) == .askServer(prompt: .unlockFirstDevicePrompt, failure: nil))
    }

    @Test func aKeychainReadThatFailedAsksForThePasswordAndKeepsItsSentenceForTheRedLine() {
        #expect(
            LockedDecisions.keychainRoute(.failed(errSecInteractionNotAllowed))
                == .askServer(prompt: .unlockPasswordPrompt, failure: .unlockKeychainUnreadable))
        #expect(Message.unlockPasswordPrompt.text == "Enter your password.")
    }

    @Test func theServersKeyringRoutesADeviceWithNoKeyUnderTheFirstStepsPrompt() {
        for prompt: Message in [.unlockFirstDevicePrompt, .unlockKeychainUnreadable, .unlockPasswordPrompt] {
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

    let endsSaying: [(SealEnd, Message)] = [
        (.refused, .wrongPassword), (.unreachable, .noConnectionToLock), (.damaged, .keyringUnusable),
        (.failed, .couldNotLock),
    ]

    @Test func aSealEndsOnAReadOfTheRecordThatHoldsNone() {
        #expect(LockedDecisions.sealEnd(.none) == .noRecord)
        #expect(LockedDecisions.sealEnd(.unreachable) == .unreachable)
        #expect(LockedDecisions.sealEnd(.sayingNothing) == .failed)
        #expect(LockedDecisions.sealEnd(verificationFailed: NotesCrypto.Error.authenticationFailed) == .refused)
        #expect(LockedDecisions.sealEnd(verificationFailed: NotesCrypto.Error.unsupportedBlobFormat) == .damaged)
        let missingField = DecodingError.keyNotFound(KeyringKey.format, .init(codingPath: [], debugDescription: ""))
        #expect(LockedDecisions.sealEnd(verificationFailed: missingField) == .damaged)
        #expect(LockedDecisions.sealEnd(verificationFailed: NotesCrypto.Error.kdfFailed(-1)) == .failed)
    }

    @Test func aTypedPasswordsRefusalIsSaidInTheSheetAndTheSessionsOnThePressOrInASheetOverItsNote() {
        for (end, message) in endsSaying {
            #expect(
                LockedDecisions.sealLanding(end, of: "a", password: .typed("typed"), selectedID: "a") == .sheet(failure: message))
            #expect(
                LockedDecisions.sealLanding(end, of: "a", password: .typed("typed"), selectedID: "b") == .sheet(failure: message))
            let said = end == .refused ? Message.changedElsewhere : message
            #expect(
                LockedDecisions.sealLanding(end, of: "a", password: .session("session"), selectedID: "a")
                    == (end == .refused ? .sheet(failure: said) : .press(failure: said)))
            #expect(
                LockedDecisions.sealLanding(end, of: "a", password: .session("session"), selectedID: "b")
                    == .press(failure: said), "no sheet opens over another note")
        }
    }

    @Test func aSealThatSealedFoundNothingOrFoundNoRecordEndsWithNoSentence() {
        for end: SealEnd in [.sealed, .gone, .noRecord] {
            #expect(LockedDecisions.sealLanding(end, of: "a", password: .typed("typed"), selectedID: "a") == .ends)
            #expect(LockedDecisions.sealLanding(end, of: "a", password: .session("session"), selectedID: "a") == .ends)
        }
    }

    @Test func onlyTheRecordsRefusalOfTheSessionsOwnPasswordDropsIt() {
        #expect(LockedDecisions.dropsTheSessionPassword(.session("session"), recordRefused: true))
        #expect(!LockedDecisions.dropsTheSessionPassword(.session("session"), recordRefused: false))
        #expect(
            !LockedDecisions.dropsTheSessionPassword(.typed("typed"), recordRefused: true),
            "a wrong typed password refused the typed one alone")
    }

    @Test func aBlobRefusingTheSessionPasswordSaysTheNoteIsTheOddOneWhileTheKeyringStillOpens() {
        #expect(LockedDecisions.verifiedOpenFailure(keyring: .opens) == .lockedWithAnotherPassword)
    }

    @Test func aBlobRefusingTheSessionPasswordSaysThePasswordChangedWhenTheKeyringRefusesItAlone() {
        #expect(LockedDecisions.verifiedOpenFailure(keyring: .refuses) == .changedElsewhere)
    }

    @Test func aBlobRefusingTheSessionPasswordSaysTheNoteWasNotUnlockedWhenTheKeyringSaysNothing() {
        #expect(LockedDecisions.verifiedOpenFailure(keyring: .unknown) == .couldNotUnlock)
    }

    @Test func aBlobRefusingTheSessionPasswordSaysWhatIsWrongWithTheKeyringWhenSomethingIs() {
        #expect(LockedDecisions.verifiedOpenFailure(keyring: .unusable) == .keyringUnusable)
        #expect(LockedDecisions.verifiedOpenFailure(keyring: .unreachable) == .noConnection)
    }

    @Test func aReadThatFailedForTransportAloneLeavesTheRecordUnreachableAndAnyOtherFailureSaysNothing() {
        #expect(LockedDecisions.recordAnswer(readFailed: NotesAPIError.network) == .missing(.unreachable))
        #expect(LockedDecisions.recordAnswer(readFailed: NotesAPIError.serverError(500)) == .missing(.sayingNothing))
        #expect(LockedDecisions.recordAnswer(readFailed: NotesAPIError.badResponse) == .missing(.sayingNothing))
    }

    @Test func onlyARefusedKeyringSaysThePasswordIsStaleAndOnlyADamagedOneSaysItIsUnusable() {
        #expect(LockedDecisions.keyringCheck(unwrapFailed: NotesCrypto.Error.authenticationFailed) == .refuses)
        #expect(
            LockedDecisions.keyringCheck(unwrapFailed: NotesCrypto.Error.unsupportedBlobFormat) == .unusable)
        let missingField = DecodingError.keyNotFound(KeyringKey.format, .init(codingPath: [], debugDescription: ""))
        #expect(LockedDecisions.keyringCheck(unwrapFailed: missingField) == .unusable)
        #expect(LockedDecisions.keyringCheck(unwrapFailed: NotesCrypto.Error.kdfFailed(-1)) == .unknown)
    }

    @Test func aKeyringPutThatFailedForTransportAloneSaysToConnectOnceTheReadSaysNothingLanded() {
        for putError in [NotesAPIError.network, NotesAPIError.serverError(500), NotesAPIError.badResponse] {
            #expect(LockedDecisions.lostPutFailure(putError: putError, keyring: .opens) == nil, "the PUT was taken")
            for keyring: LockedDecisions.KeyringCheck in [.refuses, .unusable, .unreachable, .unknown] {
                #expect(
                    LockedDecisions.lostPutFailure(putError: putError, keyring: keyring)
                        == (putError == .network ? .noConnection : .couldNotChangePassword))
            }
        }
    }

    @Test func anUnknownFormatKeepsTheTypingAndEverythingElseRefusesThePassword() {
        #expect(LockedDecisions.openEnd(refusedBy: NotesCrypto.Error.unsupportedBlobFormat) == .unreadable)
        #expect(LockedDecisions.openEnd(refusedBy: NotesCrypto.Error.authenticationFailed) == .wrongPassword)
        #expect(LockedDecisions.openEnd(refusedBy: NotesCrypto.Error.kdfFailed(-1)) == .wrongPassword)
    }

    @Test func anOpensSentenceFollowsWhoGaveThePasswordAndTheRecordsCheck() {
        for end: OpenEnd in [.opened, .moved, .gone] {
            #expect(end.sentence == nil)
        }
        #expect(OpenEnd.unreadable.sentence == .unlockNoteUnreadable)
        #expect(OpenEnd.rowUnreadable.sentence == .couldNotUnlock)
        #expect(OpenEnd.wrongPassword.sentence == .wrongPassword)
        for (check, message): (LockedDecisions.KeyringCheck, Message) in [
            (.opens, .lockedWithAnotherPassword), (.refuses, .changedElsewhere), (.unknown, .couldNotUnlock),
            (.unusable, .keyringUnusable), (.unreachable, .noConnection),
        ] {
            #expect(OpenEnd.refused(check).sentence == message)
            #expect(OpenEnd.refused(check).asksForAnotherPassword == (check == .opens))
        }
    }

    @Test func aChangeEndsOnAReadOfTheRecordThatHoldsNone() {
        #expect(LockedDecisions.changeEnd(.none) == .noRecord)
        #expect(LockedDecisions.changeEnd(.unreachable) == .failed(.noConnection))
        #expect(LockedDecisions.changeEnd(.sayingNothing) == .failed(.couldNotChangePassword))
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
            Detail.decide(lockedRow: nil, hasCopy: false, standing: nil, sealedHere: false, hasPassword: true, opening: false)
                == Detail.Decision(state: nil, startsOpen: false))
        let open = Detail.decide(
            lockedRow: "a", hasCopy: true, standing: nil, sealedHere: false, hasPassword: true, opening: false)
        #expect(open == Detail.Decision(state: nil, startsOpen: false), "an open copy gets the editor")
        #expect(
            Detail.decide(lockedRow: "a", hasCopy: false, standing: nil, sealedHere: false, hasPassword: true, opening: false)
                == Detail.Decision(state: LockedState(noteID: "a"), startsOpen: true))
        #expect(
            Detail.decide(lockedRow: "a", hasCopy: false, standing: nil, sealedHere: false, hasPassword: false, opening: false)
                == Detail.Decision(state: LockedState(noteID: "a"), startsOpen: false))
        #expect(
            Detail.decide(lockedRow: "a", hasCopy: false, standing: nil, sealedHere: true, hasPassword: true, opening: false)
                == Detail.Decision(state: LockedState(noteID: "a"), startsOpen: false), "sealed here")
        #expect(
            Detail.decide(lockedRow: "a", hasCopy: false, standing: nil, sealedHere: false, hasPassword: true, opening: true)
                == Detail.Decision(state: LockedState(noteID: "a"), startsOpen: false), "already opening")
        #expect(
            Detail.decide(
                lockedRow: "a", hasCopy: false, standing: LockedState(noteID: "a", relocked: true), sealedHere: false,
                hasPassword: true, opening: false)
                == Detail.Decision(state: LockedState(noteID: "a", relocked: true), startsOpen: false), "relocked")
        #expect(
            Detail.decide(
                lockedRow: "b", hasCopy: false, standing: LockedState(noteID: "a", relocked: true), sealedHere: false,
                hasPassword: true, opening: false)
                == Detail.Decision(state: LockedState(noteID: "b"), startsOpen: true), "the relock's look dies with its selection"
        )
    }

    @Test func theLockedStateOfAnEarlierSpellStandsAgainOnlyForTheSameLockedRow() {
        let earlier = LockedState(noteID: "a", failure: .couldNotUnlock)
        #expect(
            Detail.decide(lockedRow: "a", hasCopy: false, standing: earlier, sealedHere: false, hasPassword: true, opening: false)
                == Detail.Decision(state: earlier, startsOpen: false), "kept with its sentence, and not opened again")
        #expect(
            Detail.decide(lockedRow: "b", hasCopy: false, standing: earlier, sealedHere: false, hasPassword: true, opening: false)
                == Detail.Decision(state: LockedState(noteID: "b"), startsOpen: true), "another row starts fresh")
        #expect(
            Detail.decide(
                lockedRow: "a", hasCopy: false, standing: LockedState(noteID: "a", failure: nil, asksForPassword: true),
                sealedHere: false, hasPassword: true, opening: false)
                == Detail.Decision(state: LockedState(noteID: "a", failure: nil, asksForPassword: true), startsOpen: false))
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

    @Test func theRecordsAnswerRoutesAsTheLaunchReadsIt() {
        #expect(RecordAnswer.present(keyring).keyring == .present(keyring))
        #expect(RecordAnswer.missing(.none).keyring == .absent)
        #expect(RecordAnswer.missing(.unreachable).keyring == nil && RecordAnswer.missing(.sayingNothing).keyring == nil)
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

    @Test func aCopyIsCurrentOnlyWithTheStoreHoldingItsExactBlob() throws {
        let (blob, key) = try NotesCrypto.makeLockedNote(
            "secret", id: "0b79ec50-1111-4fbd-8654-4566a6b1a111", password: "pw 12345678")
        let copy = OpenCopy(key: key, text: "secret", blob: blob)
        #expect(copy.isCurrent(with: blob))
        #expect(!copy.isCurrent(with: blob + Data([0])))
        #expect(!copy.isCurrent(with: nil))
    }
}
