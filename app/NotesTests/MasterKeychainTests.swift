import CryptoKit
import Foundation
import NotesSync
import Security
import Testing
import os

@testable import Notes_iOS

@Suite
struct MasterKeychainTests {
    private let key = SymmetricKey(size: .bits256)
    private let service = "com.newlix.notes.tests." + UUID().uuidString

    private var refusingAdd: SecItemCalls {
        var calls = SecItemCalls.system
        calls.add = { _ in errSecInteractionNotAllowed }
        return calls
    }

    private var refusingCopy: SecItemCalls {
        var calls = SecItemCalls.system
        calls.copy = { _, _ in errSecInteractionNotAllowed }
        return calls
    }

    private var system: MasterKeychain {
        MasterKeychain(service: service, calls: .system)
    }

    @Test
    func aRefusedSaveKeepsTheKeyForTheProcessAlone() {
        let keychain = MasterKeychain(service: service, calls: refusingAdd)
        keychain.save(key)
        #expect(keychain.read() == .key(key))
        #expect(MasterKeychain(service: service, calls: refusingAdd).read() == .notFound)
    }

    @Test
    func aRefusedReadIsAFailedOneNotAnEmptyKeychain() {
        let keychain = MasterKeychain(service: service, calls: refusingCopy)
        #expect(keychain.read() == .failed(errSecInteractionNotAllowed), "a refused read read as no key")
    }

    @Test
    func aRefusedReadOfTheMasterKeySaysSoInsteadOfFindingNoKey() throws {
        let keychain = MasterKeychain(service: service, calls: refusingCopy)
        #expect(throws: KeychainReadFailure.unreadable) { try keychain.masterKey() }
    }

    /// A locked device refuses the delete (errSecInteractionNotAllowed), so the add meets the item it left.
    @Test
    func aKeyWhoseAddWasRefusedIsReadOverTheItemARefusedDeleteLeft() {
        let left = SymmetricKey(size: .bits256)
        let leftData = left.withUnsafeBytes { Data($0) }
        let deletes = OSAllocatedUnfairLock(initialState: 0)
        let keychain = MasterKeychain(
            service: service,
            calls: SecItemCalls(
                add: { _ in errSecDuplicateItem },
                copy: { _, result in
                    result = leftData as AnyObject
                    return errSecSuccess
                },
                delete: { _ in
                    deletes.withLock { $0 += 1 }
                    return errSecInteractionNotAllowed
                }))
        keychain.save(key)
        #expect(deletes.withLock { $0 } == 1, "the save did not delete through the keychain's calls")
        #expect(keychain.read() == .key(key), "the read gave the key of the item the save meant to replace")
    }

    @Test
    func theStaleKeyTeardownTakesTheKeptCopyWithTheItem() {
        let keychain = MasterKeychain(service: service, calls: refusingAdd)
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
