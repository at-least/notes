import Foundation
import Testing

@testable import Notes_iOS

@Suite
struct UITestHooksTests {
    private let plainLaunch = ["/Applications/Notes.app/Notes", "-ApplePersistenceIgnoreState", "YES"]

    @Test
    func theFlagAndAPathGiveTheStoreOfItsOwnAndTheKeychainSuffixOfItsOwn() throws {
        let hooks = try #require(
            UITestHooks.fromLaunchArguments(plainLaunch + ["-uitest-temp-store", "/tmp/notes-ui-test"]))

        #expect(hooks.tempStoreDirectory == URL(fileURLWithPath: "/tmp/notes-ui-test", isDirectory: true))
        #expect(hooks.keychainServiceSuffix == ".notes-ui-test")
    }

    @Test
    func aPlainLaunchNamesNoStore() {
        #expect(UITestHooks.fromLaunchArguments(plainLaunch) == nil)
    }

    @Test
    func theFlagWithNoPathNamesNoStore() {
        #expect(UITestHooks.fromLaunchArguments(plainLaunch + ["-uitest-temp-store"]) == nil)
    }
}
