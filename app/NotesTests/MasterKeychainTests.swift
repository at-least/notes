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

  /// Of what the system is given, and of the item that it made of it.
  @Test
  func theMasterKeysItemIsOnThisDeviceAloneAndNeverInICloudKeychain() async throws {
    defer { system.delete() }
    let given = OSAllocatedUnfairLock<[(accessible: String?, isSynchronizable: Bool?)]>(
      initialState: [])
    var calls = SecItemCalls.system
    calls.add = { item in
      let accessible = item[kSecAttrAccessible as String] as? String
      let isSynchronizable = item[kSecAttrSynchronizable as String] as? Bool
      given.withLock { $0.append((accessible, isSynchronizable)) }
      return SecItemCalls.system.add(item)
    }
    await MasterKeychain(service: service, calls: calls).save(key)

    let add = try #require(given.withLock { $0 }.first)
    let thisDeviceOnly = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
    #expect(add.accessible == thisDeviceOnly)
    #expect(add.isSynchronizable == false)
    var found: AnyObject?
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
      kSecReturnAttributes as String: true,
    ]
    try #require(SecItemCalls.system.copy(query, &found) == errSecSuccess)
    let item = try #require(found as? [String: Any])
    #expect(item[kSecAttrAccessible as String] as? String == thisDeviceOnly)
    #expect((item[kSecAttrSynchronizable as String] as? Bool ?? false) == false)
  }

  /// The item has its accessibility from its add. Named in an update too, it could have the whole update refused, and the
  /// next launch would read the key before.
  @Test
  func anAddSaysWhenTheItemCanBeReadAndAnUpdateGivesTheKeyAlone() async {
    struct Given {
      var added: [(names: Set<String>, accessible: String?)] = []
      var updated: [Set<String>] = []
    }
    defer { system.delete() }
    let given = OSAllocatedUnfairLock(initialState: Given())
    let calls = SecItemCalls(
      add: { item in
        let names = Set(item.keys)
        let accessible = item[kSecAttrAccessible as String] as? String
        given.withLock { $0.added.append((names, accessible)) }
        return SecItemCalls.system.add(item)
      },
      update: { query, attributes in
        let names = Set(attributes.keys)
        given.withLock { $0.updated.append(names) }
        return SecItemCalls.system.update(query, attributes)
      },
      copy: SecItemCalls.system.copy)
    let keychain = MasterKeychain(service: service, calls: calls)
    await keychain.save(SymmetricKey(size: .bits256))
    await keychain.save(key)

    let value = kSecValueData as String
    let calledWith = given.withLock { $0 }
    #expect(
      calledWith.updated == [[value], [value]],
      "the first save's, which finds no item, and the second's")
    #expect(
      calledWith.added.map(\.accessible)
        == [kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String])
    #expect(calledWith.added.first?.names.contains(value) == true)
    #expect(await system.read() == .key(key))
  }
}
