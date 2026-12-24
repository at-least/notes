// swift-tools-version: 6.2
// What the gate runs of this repository's own that one-gate.json cannot say. Its own package: neither the app nor the
// server resolves what this depends on.
import PackageDescription

let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

let package = Package(
  name: "notes-checks",
  platforms: [.macOS(.v26)],
  dependencies: [
    .package(url: "https://github.com/at-least/ProcessRunner.git", exact: "0.5.1")
  ],
  targets: [
    .executableTarget(
      name: "release-builds",
      dependencies: [.product(name: "ProcessRunner", package: "ProcessRunner")],
      swiftSettings: strict),
    .executableTarget(
      name: "test-plan",
      dependencies: [.product(name: "ProcessRunner", package: "ProcessRunner")],
      swiftSettings: strict),
    .testTarget(
      name: "ReleaseBuildsTests",
      dependencies: [
        "release-builds", .product(name: "ProcessRunner", package: "ProcessRunner"),
      ], swiftSettings: strict),
    .testTarget(
      name: "TestPlanTests",
      dependencies: [
        "test-plan", .product(name: "ProcessRunner", package: "ProcessRunner"),
      ], swiftSettings: strict),
  ]
)
