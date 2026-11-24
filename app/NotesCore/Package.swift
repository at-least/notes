// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NotesCore",
    platforms: [.macOS(.v26), .iOS(.v26)],
    targets: [
        .target(name: "NotesCrypto"),
        .target(name: "NotesStore", dependencies: ["NotesCrypto"]),
        .target(name: "NotesAPI"),
        .target(name: "NotesSync", dependencies: ["NotesCrypto", "NotesStore", "NotesAPI"]),
        .testTarget(name: "NotesCryptoTests", dependencies: ["NotesCrypto"]),
        .testTarget(name: "NotesStoreTests", dependencies: ["NotesStore", "NotesSync"]),
    ]
)
