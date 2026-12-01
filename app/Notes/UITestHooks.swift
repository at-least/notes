import Foundation
import NotesAPI

#if DEBUG
    /// UI tests drive the app hermetically: a launch argument swaps in the
    /// fake API (its implied companion — a per-test temp store and keychain
    /// service), so no test touches notes.example.com or the user's master
    /// key.
    ///
    /// NotesApp parses the argument once and hands the
    /// values down; nothing below the composition root reads ProcessInfo.
    enum UITestHooks {
        static let tempStoreFlag = "-uitest-temp-store"

        /// The launch's parsed hooks.
        struct Hooks: Sendable {
            /// The temp store directory, or nil when the flag was not
            /// passed (or arrived with no path).
            ///
            /// Present means the fake API: a launch that writes its store
            /// to a temp directory is a test launch, and the fake is the
            /// only thing that can back it.
            let tempStoreDirectory: URL?

            var usesFakeAPI: Bool { tempStoreDirectory != nil }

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
            return Hooks(tempStoreDirectory: tempStoreDirectory)
        }
    }
#endif
