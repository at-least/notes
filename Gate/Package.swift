// swift-tools-version: 6.2
// The gate `gate test` runs, and its `passed` command. Its own package: neither the app nor the server resolves OneGate.
import PackageDescription

let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

let package = Package(
  name: "notes-gate",
  platforms: [.macOS(.v26)],
  dependencies: [
    .package(url: "https://github.com/newlix/OneGate.git", exact: "0.24.0")
  ],
  targets: [
    .target(name: "NotesGate", dependencies: ["OneGate"], swiftSettings: strict),
    .executableTarget(name: "gate", dependencies: ["NotesGate", "OneGate"], swiftSettings: strict),
    .testTarget(
      name: "NotesGateTests", dependencies: ["NotesGate", "OneGate"], swiftSettings: strict),
  ]
)
