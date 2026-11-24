import CryptoKit
import Foundation
import Security

/// The master key's 32 bytes in this device's Keychain (PLAN.md, Crypto).
/// Never synced, never in iCloud Keychain.
enum MasterKeychain {
    /// UI tests point this at a per-test suffix (UITestHooks) so they never
    /// touch the real master key.
    private static let service: String = {
        #if DEBUG
        if let suffix = UITestHooks.keychainServiceSuffix {
            return "com.newlix.notes" + suffix
        }
        #endif
        return "com.newlix.notes"
    }()
    private static let account = "master-key"

    static func load() -> SymmetricKey? {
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
            return SymmetricKey(data: data)
        case errSecItemNotFound:
            return nil
        default:
            assertionFailure("Keychain load failed: \(status)")
            return nil
        }
    }

    static func save(_ key: SymmetricKey) {
        delete()
        let keyData = key.withUnsafeBytes { Data($0) }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: keyData,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            fatalError("Keychain save failed: \(status)")
        }
    }

    static func delete() {
        let status = SecItemDelete(baseQuery as CFDictionary)
        assert(status == errSecSuccess || status == errSecItemNotFound, "Keychain delete failed: \(status)")
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
