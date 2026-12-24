import CryptoKit
import Foundation
import NotesCrypto
import NotesSync
import Security
import os

private let keychainLog = Logger(subsystem: "com.newlix.notesapp", category: "keychain")

/// What a Keychain read found.
///
/// A failed read says nothing about the key (the device may be locked before first unlock), so it is not
/// `notFound` and the item stays.
enum KeychainRead: Equatable {
  case key(SymmetricKey)
  case notFound
  case failed(OSStatus)
}

/// The Security framework's item calls the keychain makes, given so a test can refuse one.
struct SecItemCalls: Sendable {
  var add: @Sendable ([String: Any]) -> OSStatus
  /// The item of the first dictionary takes the attributes of the second.
  var update: @Sendable ([String: Any], [String: Any]) -> OSStatus
  var copy: @Sendable ([String: Any], inout AnyObject?) -> OSStatus

  static let system = SecItemCalls(
    add: { SecItemAdd($0 as CFDictionary, nil) },
    update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
    // The pointer the inout parameter lends is used by the call alone
    copy: { unsafe SecItemCopyMatching($0 as CFDictionary, &$1) })
}

actor MasterKeychain {
  nonisolated let service: String
  private let account = "master-key"
  private let calls: SecItemCalls
  /// The key whose write the Keychain refused, for this process alone.
  private var keptKey: SymmetricKey?

  init(service: String, calls: SecItemCalls) {
    self.service = service
    self.calls = calls
  }

  /// The app's own item, on the system's Keychain calls.
  init(tempStoreSuffix: String?) {
    self.init(service: "com.newlix.notesapp" + (tempStoreSuffix ?? ""), calls: .system)
  }

  /// The kept key comes first: the item, where there is one, holds the key that the refused write was to replace.
  func read() -> KeychainRead {
    if let keptKey {
      return .key(keptKey)
    }
    var query = baseQuery
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: AnyObject?
    let status = calls.copy(query, &result)
    switch status {
    case errSecSuccess:
      guard let data = result as? Data else {
        fatalError("Keychain returned \(String(describing: result)) instead of data")
      }
      return .key(SymmetricKey(data: data))
    case errSecItemNotFound:
      return .notFound
    default:
      keychainLog.error("the Keychain item was not read: status \(status, privacy: .public)")
      return .failed(status)
    }
  }

  /// The item takes `key` in one step, so a write that is refused, or that the app does not live to make, leaves the
  /// key before it.
  ///
  /// An update names the key alone. The item has its accessibility from its add, and a Keychain that refused the attribute
  /// in an update would refuse the key with it: each launch would then come up with the key before.
  func save(_ key: SymmetricKey) {
    let held: [String: Any] = [kSecValueData as String: NotesCrypto.bytes(of: key)]
    var status = calls.update(baseQuery, held)
    if status == errSecItemNotFound {
      var item = baseQuery.merging(held) { _, new in new }
      item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = calls.add(item)
    }
    guard status == errSecSuccess else {
      keychainLog.error(
        "the Keychain item was not written, the key is kept in memory: status \(status, privacy: .public)"
      )
      keptKey = key
      return
    }
    keptKey = nil
  }

  func masterKey() throws(KeychainReadFailure) -> SymmetricKey? {
    switch read() {
    case .key(let key):
      return key
    case .notFound:
      return nil
    case .failed:
      throw KeychainReadFailure.unreadable
    }
  }

  private var baseQuery: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrSynchronizable as String: false,
    ]
  }
}
