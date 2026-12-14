// swift-tools-version: 6.2
import PackageDescription

let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

let package = Package(
  name: "NotesCore",
  platforms: [.macOS(.v26), .iOS(.v26)],
  products: [
    .library(name: "NotesCore", targets: ["NotesCrypto", "NotesAPI", "NotesSync"])
  ],
  dependencies: [
    .package(url: "git@github.com:newlix/OneDB.git", exact: "0.12.0")
  ],
  targets: [
    .target(name: "NotesCrypto", swiftSettings: strict),
    .target(name: "NotesAPI", swiftSettings: strict),
    // One target for the store and the sync: the sync rules read store internals (base, revision, isDirty) that must
    // not be public.
    .target(
      name: "NotesSync",
      dependencies: ["NotesCrypto", "NotesAPI", .product(name: "OneDB", package: "OneDB")],
      swiftSettings: strict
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
        "NotesSync", "NotesSyncTestSupport", .product(name: "OneDB", package: "OneDB"),
      ],
      swiftSettings: strict
    ),
  ]
)
