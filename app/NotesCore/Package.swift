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
    .library(name: "NotesCore", targets: ["NotesCrypto", "NotesAPI", "NotesSync"])
  ],
  dependencies: [
    .package(url: "https://github.com/at-least/OneSQLite.git", exact: "0.16.0")
  ],
  targets: [
    .target(name: "NotesCrypto", swiftSettings: library),
    .target(name: "NotesAPI", swiftSettings: library),
    // One target for the store and the sync: the sync rules read store internals (base, revision, isDirty) that must
    // not be public.
    .target(
      name: "NotesSync",
      dependencies: ["NotesCrypto", "NotesAPI", .product(name: "OneSQLite", package: "OneSQLite")],
      swiftSettings: library
    ),
    .target(
      name: "NotesSyncTestSupport",
      dependencies: ["NotesCrypto", "NotesAPI", "NotesSync"],
      path: "Tests/NotesSyncTestSupport",
      swiftSettings: strict
    ),
    .testTarget(
      name: "NotesCryptoTests", dependencies: ["NotesCrypto"], swiftSettings: strict
    ),
    .testTarget(
      name: "NotesSyncAcceptanceTests",
      dependencies: ["NotesCrypto", "NotesAPI", "NotesSync", "NotesSyncTestSupport"],
      swiftSettings: strict
    ),
    .testTarget(
      name: "NotesSyncTests",
      dependencies: [
        "NotesCrypto", "NotesAPI", "NotesSync", "NotesSyncTestSupport",
        .product(name: "OneSQLite", package: "OneSQLite"),
      ],
      swiftSettings: strict
    ),
  ]
)
