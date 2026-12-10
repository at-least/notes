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

struct MasterKeychain: Sendable {
    let service: String
    private let account = "master-key"
    private let add: @Sendable ([String: Any]) -> OSStatus
    private let copy: @Sendable ([String: Any], inout AnyObject?) -> OSStatus
    private let memory = MemoryKey()

    static let systemAdd: @Sendable ([String: Any]) -> OSStatus = { SecItemAdd($0 as CFDictionary, nil) }
    static let systemCopy: @Sendable ([String: Any], inout AnyObject?) -> OSStatus = {
        SecItemCopyMatching($0 as CFDictionary, &$1)
    }

    init(
        service: String, add: @escaping @Sendable ([String: Any]) -> OSStatus,
        copy: @escaping @Sendable ([String: Any], inout AnyObject?) -> OSStatus
    ) {
        self.service = service
        self.add = add
        self.copy = copy
    }

    /// The app's own item, on the system's Keychain calls.
    init(tempStoreSuffix: String?) {
        self.init(service: "com.newlix.notes" + (tempStoreSuffix ?? ""), add: Self.systemAdd, copy: Self.systemCopy)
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
        let status = copy(query, &result)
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
        let status = add(attributes)
        if status != errSecSuccess {
            keychainLog.error("the Keychain item was not added, the key is kept in memory: status \(status, privacy: .public)")
            memory.key = key
        }
    }

    func delete() {
        let status = SecItemDelete(baseQuery as CFDictionary)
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
