// swift-tools-version: 6.2
import PackageDescription

let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

// What a library's target takes too: each public type says whether it is Sendable.
let library = strict + [.treatWarning("ExplicitSendable", as: .error)]

let package = Package(
  name: "NotesCore",
  platforms: [.macOS(.v26), .iOS(.v26)],
  products: [
    .library(name: "NotesCore", targets: ["NotesLog", "NotesCrypto", "NotesAPI", "NotesSync"])
  ],
  dependencies: [
    .package(url: "https://github.com/at-least/one-sqlite.git", exact: "0.26.1")
  ],
  targets: [
    .target(name: "NotesLog", swiftSettings: library),
    .target(name: "NotesCrypto", dependencies: ["NotesLog"], swiftSettings: library),
    .target(name: "NotesAPI", dependencies: ["NotesLog"], swiftSettings: library),
    // One target for the store and the sync: the sync rules read store internals (base, revision, waiting) that must
    // not be public.
    .target(
      name: "NotesSync",
      dependencies: [
        "NotesLog", "NotesCrypto", "NotesAPI", .product(name: "OneSQLite", package: "one-sqlite"),
      ],
      swiftSettings: library
    ),
    .target(
      name: "NotesSyncTestSupport",
      dependencies: ["NotesCrypto", "NotesAPI", "NotesSync"],
      path: "Tests/NotesSyncTestSupport",
      swiftSettings: strict
    ),
    .testTarget(
      name: "NotesCryptoTests", dependencies: ["NotesLog", "NotesCrypto", "NotesSyncTestSupport"],
      swiftSettings: strict
    ),
    .testTarget(
      name: "NotesSyncAcceptanceTests",
      dependencies: ["NotesLog", "NotesCrypto", "NotesAPI", "NotesSync", "NotesSyncTestSupport"],
      swiftSettings: strict
    ),
    .testTarget(
      name: "NotesSyncTests",
      dependencies: [
        "NotesLog", "NotesCrypto", "NotesAPI", "NotesSync", "NotesSyncTestSupport",
        .product(name: "OneSQLite", package: "one-sqlite"),
        .product(name: "OneSQLiteTesting", package: "one-sqlite"),
      ],
      swiftSettings: strict
    ),
  ]
)
