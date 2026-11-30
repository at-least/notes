import Foundation
import NotesAPI

#if DEBUG
    /// UI tests drive the app hermetically: launch arguments swap in the fake
    /// API and per-test temp paths, so no test touches notes.example.com or the
    /// user's master key.
    ///
    /// NotesApp parses the arguments once and hands the
    /// values down; nothing below the composition root reads ProcessInfo.
    enum UITestHooks {
        static let fakeAPIFlag = "-uitest-fake-api"
        static let tempStoreFlag = "-uitest-temp-store"

        /// The launch's parsed hooks.
        struct Hooks: Sendable {
            /// The fake API flag was passed.
            let usesFakeAPI: Bool
            /// The temp store directory, or nil when the flag was not
            /// passed (or arrived with no path).
            let tempStoreDirectory: URL?

            /// Keychain service suffix derived from the temp store path: unique per
            /// test, stable across relaunches within one test.
            var keychainServiceSuffix: String? {
                tempStoreDirectory.map { "." + $0.lastPathComponent }
            }
        }

        /// Parses the hooks out of the process's launch arguments.
        ///
        /// - Complexity: O(n) in the launch arguments.
        static func fromEnvironment() -> Hooks {
            let arguments = ProcessInfo.processInfo.arguments
            let tempStoreDirectory: URL?
            if let index = arguments.firstIndex(of: tempStoreFlag),
                arguments.indices.contains(index + 1)
            {
                tempStoreDirectory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            } else {
                tempStoreDirectory = nil
            }
            return Hooks(
                usesFakeAPI: arguments.contains(fakeAPIFlag),
                tempStoreDirectory: tempStoreDirectory
            )
        }
    }
#endif
