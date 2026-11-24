// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NotesCore",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "NotesCore", targets: ["NotesCrypto", "NotesAPI", "NotesSync"]),
    ],
    targets: [
        .target(name: "NotesCrypto"),
        .target(name: "NotesAPI"),
        // LocalStore and Sync stay in one target: the sync rules touch store
        // internals (baseVersion, localRev, cursor) that must not be public.
        .target(name: "NotesSync", dependencies: ["NotesCrypto", "NotesAPI"]),
        .testTarget(name: "NotesCryptoTests", dependencies: ["NotesCrypto"]),
        .testTarget(name: "NotesSyncTests", dependencies: ["NotesSync", "NotesAPI"]),
    ]
)
