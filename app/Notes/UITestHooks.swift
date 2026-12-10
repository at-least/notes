import Foundation

#if DEBUG
    struct UITestHooks: Sendable {
        private static let tempStoreFlag = "-uitest-temp-store"

        let tempStoreDirectory: URL

        var keychainServiceSuffix: String {
            "." + tempStoreDirectory.lastPathComponent
        }

        init?(launchArguments arguments: [String]) {
            guard let index = arguments.firstIndex(of: Self.tempStoreFlag), arguments.indices.contains(index + 1) else {
                return nil
            }
            tempStoreDirectory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        }
    }
#endif
