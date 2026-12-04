import CryptoKit
import Foundation
import NotesSync
import Security

/// What reading the Keychain item gave.
///
/// The three are kept apart because the app answers each differently: no
/// item routes like a new device, and only a stale key may delete the item.
/// A read that failed says nothing about the key — the device may be locked
/// before first unlock — so it gets its own sentences and the item stays
/// (user 2026-12-02).
enum KeychainRead: Equatable {
    case key(SymmetricKey)
    case notFound
    case failed(OSStatus)
}

/// The master key's Keychain storage: one instance for the app's process,
/// built in NotesApp with its service name.
struct MasterKeychain: Sendable {
    private let service: String
    private let account = "master-key"
    /// The key a refused save left, for this process alone (user 2026-12-02).
    private let memory = MemoryKey()

    /// The app's keychain: the service gains the UI-test temp store
    /// directory's suffix, so one test's keys never meet another test's or
    /// the user's; with no suffix the plain app service stands.
    static func app(tempStoreSuffix: String?) -> MasterKeychain {
        MasterKeychain(service: "com.newlix.notes" + (tempStoreSuffix ?? ""))
    }

    func read() -> KeychainRead {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else {
                fatalError("Keychain returned \(String(describing: result)) instead of data")
            }
            return .key(SymmetricKey(data: data))
        case errSecItemNotFound:
            // A save the Keychain refused left the key in memory: it stands
            // in for the item until the process ends.
            if let key = memory.key {
                return .key(key)
            }
            return .notFound
        default:
            return .failed(status)
        }
    }

    /// Puts the key in the Keychain, replacing the item.
    ///
    /// A refused save keeps the key in memory instead: the key is the right
    /// one (setup made it, or the keyring verified the password that
    /// unwrapped it), so this process goes on syncing, and the next launch
    /// asks again (user 2026-12-02). Whether the Keychain took it.
    @discardableResult
    func save(_ key: SymmetricKey) -> Bool {
        delete()
        var attributes = baseQuery
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attributes[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            memory.key = key
            return false
        }
        return true
    }

    /// Deletes the item, and the in-memory copy with it: only the stale-key
    /// teardown calls this, and that key is stale.
    func delete() {
        let status = SecItemDelete(baseQuery as CFDictionary)
        assert(status == errSecSuccess || status == errSecItemNotFound, "Keychain delete failed: \(status)")
        memory.key = nil
    }

    /// The key for the sync: nil with no item, a throw when the item cannot
    /// be read.
    ///
    /// Not "no key" for a failed read, which routes as a new device, and
    /// never the item's deletion (user 2026-12-02).
    func masterKey() throws -> SymmetricKey? {
        switch read() {
        case .key(let key):
            return key
        case .notFound:
            return nil
        case .failed:
            throw KeychainReadFailure.keychainUnreadable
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

/// The key a refused Keychain save left, read on the sync's actor and
/// written on the main actor.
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
