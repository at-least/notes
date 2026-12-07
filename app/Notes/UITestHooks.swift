import Foundation

#if DEBUG
    /// What a UI test's launch hands the app: a store of its own, served by the fake server in this process.
    struct UITestHooks: Sendable {
        private static let tempStoreFlag = "-uitest-temp-store"

        let tempStoreDirectory: URL

        var keychainServiceSuffix: String {
            "." + tempStoreDirectory.lastPathComponent
        }

        /// Nil for a launch that names no store of its own.
        static func fromLaunchArguments(_ arguments: [String]) -> UITestHooks? {
            guard let index = arguments.firstIndex(of: tempStoreFlag), arguments.indices.contains(index + 1) else {
                return nil
            }
            return UITestHooks(tempStoreDirectory: URL(fileURLWithPath: arguments[index + 1], isDirectory: true))
        }
    }
#endif
