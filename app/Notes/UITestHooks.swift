import Foundation
import NotesAPI

#if DEBUG
/// UI tests drive the app hermetically (PLAN.md stage 5): launch arguments
/// swap the real server for an in-process fake and point the store and the
/// Keychain at per-test temp paths, so no test touches notes.example.com or the
/// user's master key.
enum UITestHooks {
    static let fakeAPIFlag = "-uitest-fake-api"
    static let tempStoreFlag = "-uitest-temp-store"

    private static let arguments = ProcessInfo.processInfo.arguments

    static var fakeAPIRequested: Bool {
        arguments.contains(fakeAPIFlag)
    }

    /// The per-test directory after -uitest-temp-store, or nil.
    static func tempStoreDirectory() -> URL? {
        guard let index = arguments.firstIndex(of: tempStoreFlag),
              arguments.indices.contains(index + 1)
        else { return nil }
        return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
    }

    /// Keychain service suffix derived from the temp store path: unique per
    /// test, stable across relaunches within one test.
    static var keychainServiceSuffix: String? {
        tempStoreDirectory().map { "." + $0.lastPathComponent }
    }
}
#endif
