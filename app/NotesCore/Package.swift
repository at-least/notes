// swift-tools-version: 6.2
import PackageDescription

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
        // One target for the store and the sync: the sync rules read store internals (base, revision, isDirty) that must
        // not be public.
        .target(
            name: "NotesSync", dependencies: ["NotesCrypto", "NotesAPI"],
            swiftSettings: warningsAreErrors
        ),
        .target(
            name: "NotesSyncTestSupport",
            dependencies: ["NotesCrypto", "NotesAPI", "NotesSync"],
            path: "Tests/NotesSyncTestSupport",
            swiftSettings: warningsAreErrors
        ),
        .testTarget(
            name: "NotesCryptoTests", dependencies: ["NotesCrypto"], swiftSettings: warningsAreErrors
        ),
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
