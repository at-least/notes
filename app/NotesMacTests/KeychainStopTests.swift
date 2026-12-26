import Foundation
import Testing

@testable import Notes

/// Here and not beside the Keychain's other tests, as only a Mac's process can start the one that is to stop.
@Suite struct KeychainStopTests {
  /// What the Keychain gives for the item can be the key, in whatever form it comes.
  @Test func theStopOnAnItemOfAnotherFormNamesItsTypeAndShowsNothingOfIt() async throws {
    let ended = await #expect(
      processExitsWith: .failure, observing: [\.standardErrorContent]
    ) {
      let calls = SecItemCalls(
        add: { _ in errSecSuccess }, update: { _, _ in errSecSuccess },
        copy: { _, result in
          result = "tortoise" as NSString
          return errSecSuccess
        })
      _ = await MasterKeychain(service: "in memory", calls: calls).read()
    }
    let said = String(decoding: try #require(ended).standardErrorContent, as: UTF8.self)
    #expect(said.contains("the Keychain returned "), "\(said)")
    #expect(said.contains(" instead of data"), "\(said)")
    #expect(!said.contains("tortoise"))
  }
}
