import CryptoKit
import Foundation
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
    var copy: @Sendable ([String: Any], inout AnyObject?) -> OSStatus
    var delete: @Sendable ([String: Any]) -> OSStatus

    static let system = SecItemCalls(
        add: { SecItemAdd($0 as CFDictionary, nil) },
        copy: { SecItemCopyMatching($0 as CFDictionary, &$1) },
        delete: { SecItemDelete($0 as CFDictionary) })
}

struct MasterKeychain: Sendable {
    let service: String
    private let account = "master-key"
    private let calls: SecItemCalls
    private let memory = MemoryKey()

    init(service: String, calls: SecItemCalls) {
        self.service = service
        self.calls = calls
    }

    /// The app's own item, on the system's Keychain calls.
    init(tempStoreSuffix: String?) {
        self.init(service: "com.newlix.notes" + (tempStoreSuffix ?? ""), calls: .system)
    }

    /// A key the last save kept in memory comes first: the save's delete may have been refused, and the item it
    /// left holds the key that save replaced.
    func read() -> KeychainRead {
        if let key = memory.key {
            return .key(key)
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

    func save(_ key: SymmetricKey) {
        delete()
        var attributes = baseQuery
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attributes[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        let status = calls.add(attributes)
        if status != errSecSuccess {
            keychainLog.error("the Keychain item was not added, the key is kept in memory: status \(status, privacy: .public)")
            memory.key = key
        }
    }

    func delete() {
        let status = calls.delete(baseQuery)
        if status != errSecSuccess, status != errSecItemNotFound {
            // A locked device refuses the delete (errSecInteractionNotAllowed).
            keychainLog.error("the Keychain item was not deleted: status \(status, privacy: .public)")
        }
        memory.key = nil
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

/// The key a refused Keychain add keeps for this run: read on the sync's actor and written on the main actor, hence
/// the lock.
private final class MemoryKey: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: SymmetricKey?

    var key: SymmetricKey? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            stored = newValue
        }
    }
}
