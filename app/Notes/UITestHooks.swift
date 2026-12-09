import Foundation

#if DEBUG
    struct UITestHooks: Sendable {
        private static let tempStoreFlag = "-uitest-temp-store"

        let tempStoreDirectory: URL

        var keychainServiceSuffix: String {
            "." + tempStoreDirectory.lastPathComponent
        }

        static func fromLaunchArguments(_ arguments: [String]) -> UITestHooks? {
            guard let index = arguments.firstIndex(of: tempStoreFlag), arguments.indices.contains(index + 1) else {
                return nil
            }
            return UITestHooks(tempStoreDirectory: URL(fileURLWithPath: arguments[index + 1], isDirectory: true))
        }
    }
#endif
