import Foundation
import NotesAPI
import Testing

@testable import Notes_iOS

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
