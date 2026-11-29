// swift-tools-version: 6.2
import PackageDescription

// the gate refuses a warning as it does an error (swift.md decision 10)
let warningsAreErrors: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
    name: "NotesCore",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "NotesCore", targets: ["NotesCrypto", "NotesAPI", "NotesSync"])
    ],
    targets: [
        .target(name: "NotesCrypto", swiftSettings: warningsAreErrors),
        .target(name: "NotesAPI", swiftSettings: warningsAreErrors),
        // LocalStore and Sync stay in one target: the sync rules touch store
        // internals (baseVersion, revision, dirty, the resume keys) that must
        // not be public.
        .target(
            name: "NotesSync", dependencies: ["NotesCrypto", "NotesAPI"],
            swiftSettings: warningsAreErrors
        ),
        // Fixtures both test packages share: the in-process fake server and
        // the client setup.
        .target(
            name: "NotesSyncTestSupport",
            dependencies: ["NotesCrypto", "NotesAPI", "NotesSync"],
            path: "Tests/NotesSyncTestSupport",
            swiftSettings: warningsAreErrors
        ),
        .testTarget(
            name: "NotesCryptoTests", dependencies: ["NotesCrypto"], swiftSettings: warningsAreErrors
        ),
        // Acceptance: in through the entry points alone, the server faked in
        // process; the gate rejects an @testable import or store-file access
        // here.
        .testTarget(
            name: "NotesSyncAcceptanceTests",
            dependencies: ["NotesCrypto", "NotesAPI", "NotesSync", "NotesSyncTestSupport"],
            swiftSettings: warningsAreErrors
        ),
        .testTarget(
            name: "NotesSyncTests", dependencies: ["NotesSync", "NotesSyncTestSupport"],
            swiftSettings: warningsAreErrors
        ),
    ]
)
