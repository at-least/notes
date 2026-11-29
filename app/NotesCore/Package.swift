// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NotesCore",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "NotesCore", targets: ["NotesCrypto", "NotesAPI", "NotesSync"])
    ],
    targets: [
        .target(name: "NotesCrypto"),
        .target(name: "NotesAPI"),
        // LocalStore and Sync stay in one target: the sync rules touch store
        // internals (baseVersion, localRev, cursor) that must not be public.
        .target(name: "NotesSync", dependencies: ["NotesCrypto", "NotesAPI"]),
        // Fixtures both test packages share: the in-process fake server and
        // the client setup.
        .target(
            name: "NotesSyncTestSupport",
            dependencies: ["NotesCrypto", "NotesAPI", "NotesSync"],
            path: "Tests/NotesSyncTestSupport"
        ),
        .testTarget(name: "NotesCryptoTests", dependencies: ["NotesCrypto"]),
        // Acceptance: in through the entry points alone, the server faked in
        // process; the gate rejects an @testable import or store-file access
        // here.
        .testTarget(
            name: "NotesSyncAcceptanceTests",
            dependencies: ["NotesCrypto", "NotesAPI", "NotesSync", "NotesSyncTestSupport"]
        ),
        .testTarget(name: "NotesSyncTests", dependencies: ["NotesSync", "NotesSyncTestSupport"]),
    ]
)
