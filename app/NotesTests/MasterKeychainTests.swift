import CryptoKit
import Foundation
import NotesSync
import Security
import Testing

@testable import Notes_iOS

@Suite
struct MasterKeychainTests {
    private let key = SymmetricKey(size: .bits256)
    private let service = "com.newlix.notes.tests." + UUID().uuidString

    private let refused: @Sendable ([String: Any]) -> OSStatus = { _ in errSecInteractionNotAllowed }
    private let refusedRead: @Sendable ([String: Any], inout AnyObject?) -> OSStatus = { _, _ in errSecInteractionNotAllowed }

    private var system: MasterKeychain {
        MasterKeychain(service: service, add: MasterKeychain.systemAdd, copy: MasterKeychain.systemCopy)
    }

    @Test
    func aRefusedSaveKeepsTheKeyForTheProcessAlone() {
        let keychain = MasterKeychain(service: service, add: refused, copy: MasterKeychain.systemCopy)
        keychain.save(key)
        #expect(keychain.read() == .key(key))
        #expect(MasterKeychain(service: service, add: refused, copy: MasterKeychain.systemCopy).read() == .notFound)
    }

    @Test
    func aRefusedReadIsAFailedOneNotAnEmptyKeychain() {
        let keychain = MasterKeychain(service: service, add: MasterKeychain.systemAdd, copy: refusedRead)
        #expect(keychain.read() == .failed(errSecInteractionNotAllowed), "a refused read read as no key")
    }

    @Test
    func aRefusedReadOfTheMasterKeySaysSoInsteadOfFindingNoKey() throws {
        let keychain = MasterKeychain(service: service, add: MasterKeychain.systemAdd, copy: refusedRead)
        #expect(throws: KeychainReadFailure.unreadable) { try keychain.masterKey() }
    }

    /// The copy answers with the item a refused delete left: SecItemDelete refuses on a locked device.
    @Test
    func aKeyWhoseAddWasRefusedIsReadOverTheItemARefusedDeleteLeft() {
        let left = SymmetricKey(size: .bits256)
        let leftData = left.withUnsafeBytes { Data($0) }
        let keychain = MasterKeychain(
            service: service, add: { _ in errSecDuplicateItem },
            copy: { _, result in
                result = leftData as AnyObject
                return errSecSuccess
            })
        keychain.save(key)
        #expect(keychain.read() == .key(key), "the read gave the key of the item the save meant to replace")
    }

    @Test
    func theStaleKeyTeardownTakesTheKeptCopyWithTheItem() {
        let keychain = MasterKeychain(service: service, add: refused, copy: MasterKeychain.systemCopy)
        keychain.save(key)
        keychain.delete()
        #expect(keychain.read() == .notFound)
    }

    @Test
    func aSaveTheKeychainTookIsTheNextInstanceSItem() {
        let keychain = system
        defer { keychain.delete() }
        keychain.save(key)
        #expect(system.read() == .key(key))
    }

    @Test
    func aSecondSaveReplacesTheItem() {
        let keychain = system
        defer { keychain.delete() }
        keychain.save(SymmetricKey(size: .bits256))
        keychain.save(key)
        #expect(system.read() == .key(key), "the item still holds the key the save replaced")
    }
}
