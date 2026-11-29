import Foundation
import NotesAPI

#if DEBUG
    /// UI tests drive the app hermetically: launch arguments swap in the fake
    /// API and per-test temp paths, so no test touches notes.example.com or the
    /// user's master key.
    enum UITestHooks {
        static let fakeAPIFlag = "-uitest-fake-api"
        static let tempStoreFlag = "-uitest-temp-store"

        private static let arguments = ProcessInfo.processInfo.arguments

        /// Whether the fake API launch flag was passed.
        ///
        /// - Complexity: O(n) in the launch arguments.
        static var isFakeAPIRequested: Bool {
            arguments.contains(fakeAPIFlag)
        }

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
