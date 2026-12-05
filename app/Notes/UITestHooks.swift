import Foundation

#if DEBUG
    /// NotesApp parses the argument once and hands the values down: nothing below the composition root reads
    /// ProcessInfo.
    enum UITestHooks {
        private static let tempStoreFlag = "-uitest-temp-store"

        struct Hooks: Sendable {
            let tempStoreDirectory: URL?

            var usesFakeAPI: Bool { tempStoreDirectory != nil }

            var keychainServiceSuffix: String? {
                tempStoreDirectory.map { "." + $0.lastPathComponent }
            }
        }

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
