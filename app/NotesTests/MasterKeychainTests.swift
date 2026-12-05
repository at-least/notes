// Unit tests for the master key's Keychain storage, on the simulator's real
// Keychain.
import CryptoKit
import Foundation
import Security
import Testing

@testable import Notes_iOS

@Suite
struct MasterKeychainTests {
    private let key = SymmetricKey(size: .bits256)
    private let service = "com.newlix.notes.tests." + UUID().uuidString

    /// The Keychain's answer to a save that is refused.
    private let refused: @Sendable ([String: Any]) -> OSStatus = { _ in errSecInteractionNotAllowed }

    @Test
    func aRefusedSaveKeepsTheKeyForTheProcessAlone() {
        let keychain = MasterKeychain(service: service, add: refused)
        keychain.save(key)
        #expect(keychain.read() == .key(key))
        // The next launch is a new process: it finds no item and asks again.
        #expect(MasterKeychain(service: service, add: refused).read() == .notFound)
    }

    @Test
    func theStaleKeyTeardownTakesTheKeptCopyWithTheItem() {
        let keychain = MasterKeychain(service: service, add: refused)
        keychain.save(key)
        keychain.delete()
        #expect(keychain.read() == .notFound)
    }

    @Test
    func aSaveTheKeychainTookIsTheNextInstanceSItem() {
        let keychain = MasterKeychain(service: service)
        defer { keychain.delete() }
        keychain.save(key)
        #expect(MasterKeychain(service: service).read() == .key(key))
    }

    @Test
    func aSecondSaveReplacesTheItem() {
        let keychain = MasterKeychain(service: service)
        defer { keychain.delete() }
        keychain.save(SymmetricKey(size: .bits256))
        keychain.save(key)
        #expect(MasterKeychain(service: service).read() == .key(key), "the item still holds the key the save replaced")
    }
}
