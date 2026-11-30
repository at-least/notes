// Unit tests for the app's setup-conflict recovery: they hold the decision
// table AppModel.setupConflictRecovery(existingKeyring:) — a present keyring
// sends setup's typed password to the unlock screen against that very
// keyring, while an absent keyring and a failed keyring read send setup back
// through its server check. Values alone: no api, no store, no keychain, no
// app launch.
import Foundation
import NotesAPI
import Testing

@testable import Notes_iOS

// @MainActor: the recovery is a static member of the @MainActor AppModel,
// and the tests call it synchronously.
@Suite
@MainActor
struct SetupConflictRecoveryTests {
    @Test func aPresentKeyringSendsSetupIntoUnlockWithThatKeyringCarriedThrough() {
        let keyring = KeyringResponse(version: 3, blob: Data([0x01, 0x02, 0x03]))
        #expect(AppModel.setupConflictRecovery(existingKeyring: .present(keyring)) == .unlockWithTypedPassword(keyring))
    }

    @Test func anAbsentKeyringSendsSetupBackThroughItsServerCheck() {
        #expect(AppModel.setupConflictRecovery(existingKeyring: .absent) == .recheckServer)
    }

    @Test func aFailedKeyringReadSendsSetupBackThroughItsServerCheck() {
        #expect(AppModel.setupConflictRecovery(existingKeyring: nil) == .recheckServer)
    }
}
