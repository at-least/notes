import Foundation
import Security

// The one file that calls the system's Keychain, apart from what uses it: app/Package.swift leaves it out, as an item that
// a test of the Mac's code made would be in the login keychain of whoever is signed in.

extension SecItemCalls {
  static let system = SecItemCalls(
    add: { SecItemAdd($0 as CFDictionary, nil) },
    update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
    // The pointer the inout parameter lends is used by the call alone
    copy: { unsafe SecItemCopyMatching($0 as CFDictionary, &$1) })
}

extension MasterKeychain {
  /// The app's own item, on the system's Keychain calls.
  init(tempStoreSuffix: String?) {
    self.init(service: "com.newlix.notesapp" + (tempStoreSuffix ?? ""), calls: .system)
  }
}
