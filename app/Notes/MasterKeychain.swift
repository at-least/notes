import CryptoKit
import Foundation
import Security

/// The master key's Keychain storage: one instance for the app's process,
/// built in NotesApp with its service name.
struct MasterKeychain {
    private let service: String
    private let account = "master-key"

    /// The app's keychain: the service gains the UI-test temp store
    /// directory's suffix, so one test's keys never meet another test's or
    /// the user's; with no suffix the plain app service stands.
    static func app(tempStoreSuffix: String?) -> MasterKeychain {
        MasterKeychain(service: "com.newlix.notes" + (tempStoreSuffix ?? ""))
    }

    func load() -> SymmetricKey? {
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

    func save(_ key: SymmetricKey) {
        delete()
        var attributes = baseQuery
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attributes[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            fatalError("Keychain save failed: \(status)")
        }
    }

    func delete() {
        let status = SecItemDelete(baseQuery as CFDictionary)
        assert(status == errSecSuccess || status == errSecItemNotFound, "Keychain delete failed: \(status)")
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
