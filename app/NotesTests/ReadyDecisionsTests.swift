// Unit tests for the ready state's decisions over values: the selection
// after a delete, and the route of a device with no key by the server's
// keyring and the unlock screen's standing prompt. No api, no store, no
// keychain, no app launch.
import Foundation
import NotesAPI
import Testing

@testable import Notes_iOS

@Suite
struct ReadyDecisionsTests {
    private let keyring = KeyringResponse(version: 2, blob: Data([0x01]))

    // MARK: the selection after a delete

    @Test func aDeletedSelectedNoteHandsTheSelectionToTheNoteAtItsPosition() {
        #expect(AppModel.selectionAfterDelete(deletedID: "b", in: ["a", "b", "c"], selectedID: "b") == "c")
        #expect(AppModel.selectionAfterDelete(deletedID: "a", in: ["a", "b", "c"], selectedID: "a") == "b")
    }

    @Test func theLastDeletedNoteHandsTheSelectionToTheNewLast() {
        #expect(AppModel.selectionAfterDelete(deletedID: "c", in: ["a", "b", "c"], selectedID: "c") == "b")
    }

    @Test func theOnlyNoteLeavesNothingSelected() {
        #expect(AppModel.selectionAfterDelete(deletedID: "a", in: ["a"], selectedID: "a") == nil)
    }

    @Test func aDeletedNoteThatWasNotTheSelectionMovesNothing() {
        #expect(AppModel.selectionAfterDelete(deletedID: "b", in: ["a", "b", "c"], selectedID: "a") == nil)
        #expect(AppModel.selectionAfterDelete(deletedID: "b", in: ["a", "b", "c"], selectedID: nil) == nil)
    }

    @Test func theRuleReadsTheListAsTheSearchLeftIt() {
        // A search filtered the list to these two: the neighbor is taken
        // from what was on screen, not from every note.
        #expect(AppModel.selectionAfterDelete(deletedID: "x", in: ["x", "y"], selectedID: "x") == "y")
    }

    // MARK: the keyring's route

    @Test func aPresentKeyringIsTheUnlockScreenWithTheStandingPrompt() {
        #expect(
            LockedDecisions.keyringRoute(keyring: .present(keyring), prompt: .changedElsewhere)
                == .unlock(prompt: .changedElsewhere, keyring: keyring))
        #expect(
            LockedDecisions.keyringRoute(keyring: .present(keyring), prompt: .unlockFirstDevicePrompt)
                == .unlock(prompt: .unlockFirstDevicePrompt, keyring: keyring))
    }

    @Test func anAbsentKeyringIsSetupAndAFailedReadIsNoConnectionWhateverThePrompt() {
        #expect(LockedDecisions.keyringRoute(keyring: .absent, prompt: .changedElsewhere) == .setup)
        #expect(LockedDecisions.keyringRoute(keyring: nil, prompt: .changedElsewhere) == .noConnection)
    }
}
