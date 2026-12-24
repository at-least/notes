import CryptoKit
import Foundation
import NotesCrypto
import NotesSync
import Security
import Testing
import os

@testable import Notes_iOS

extension MasterKeychain {
  /// Takes the item away, as nothing in the app does. Not isolated, so that a test's `defer` can call it.
  nonisolated func delete() {
    SecItemDelete(
      [kSecClass: kSecClassGenericPassword, kSecAttrService: service] as [CFString: Any]
        as CFDictionary)
  }
}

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
  func aRefusedSaveKeepsTheKeyForTheProcessAlone() async {
    let keychain = MasterKeychain(service: service, calls: refusingAdd)
    await keychain.save(key)
    #expect(await keychain.read() == .key(key))
    #expect(await MasterKeychain(service: service, calls: refusingAdd).read() == .notFound)
  }

  @Test
  func aRefusedReadIsAFailedOneNotAnEmptyKeychain() async {
    let keychain = MasterKeychain(service: service, calls: refusingCopy)
    #expect(
      await keychain.read() == .failed(errSecInteractionNotAllowed), "a refused read read as no key"
    )
  }

  @Test
  func aRefusedReadOfTheMasterKeySaysSoInsteadOfFindingNoKey() async throws {
    let keychain = MasterKeychain(service: service, calls: refusingCopy)
    await #expect(throws: KeychainReadFailure.unreadable) { try await keychain.masterKey() }
  }

  /// The refused write leaves the item as it was: an app that is quit then comes up with the key before.
  @Test
  func aKeyWhoseWriteOverAnItemWasRefusedIsReadInThisProcessAndTheItemStays() async {
    let before = SymmetricKey(size: .bits256)
    defer { system.delete() }
    await system.save(before)
    var refusingUpdate = SecItemCalls.system
    refusingUpdate.update = { _, _ in errSecInteractionNotAllowed }
    let keychain = MasterKeychain(service: service, calls: refusingUpdate)

    await keychain.save(key)
    #expect(
      await keychain.read() == .key(key),
      "the read gave the key of the item the save meant to replace")
    #expect(await system.read() == .key(before))
  }

  @Test
  func aSaveTheKeychainTookEndsTheKeyThatARefusedOneKept() async {
    defer { system.delete() }
    let refuses = OSAllocatedUnfairLock(initialState: true)
    var calls = SecItemCalls.system
    calls.add = {
      refuses.withLock { $0 } ? errSecInteractionNotAllowed : SecItemCalls.system.add($0)
    }
    let keychain = MasterKeychain(service: service, calls: calls)
    await keychain.save(SymmetricKey(size: .bits256))
    refuses.withLock { $0 = false }

    await keychain.save(key)
    #expect(await keychain.read() == .key(key))
  }

  @Test
  func aSaveTheKeychainTookIsTheNextInstanceSItem() async {
    let keychain = system
    defer { keychain.delete() }
    await keychain.save(key)
    #expect(await system.read() == .key(key))
  }

  @Test
  func aSecondSaveReplacesTheItem() async {
    let keychain = system
    defer { keychain.delete() }
    await keychain.save(SymmetricKey(size: .bits256))
    await keychain.save(key)
    #expect(await system.read() == .key(key), "the item still holds the key the save replaced")
  }
}
