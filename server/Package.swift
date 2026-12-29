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
  name: "notes-server",
  platforms: [.macOS(.v26)],
  products: [
    .executable(name: "notes", targets: ["notes"]),
    .executable(name: "notes-rehearsal", targets: ["RehearsalServer"]),
  ],
  dependencies: [
    .package(url: "https://github.com/at-least/one-sqlite.git", exact: "0.31.2"),
    // Swift has no official HTTP server library; Hummingbird 2's own server on SwiftNIO (HummingbirdCore) without the
    // framework above it (its router and the rest), and only NotesHTTP imports it
    .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.29.0"),
    // Hummingbird's base, named for what the HTTP target takes of it, the buffers a body is read into and written from
    // (NIOCore), and for the event loops that a program gives the server (NIOPosix)
    .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.0"),
    // Hummingbird's base, named for the HTTP field types the HTTP target reads (a header by its name)
    .package(url: "https://github.com/apple/swift-http-types.git", exact: "1.8.0"),
    // the logging API Hummingbird logs through, and the server's and the store's own lines
    .package(url: "https://github.com/apple/swift-log.git", exact: "1.18.0"),
    // the server's run and stop: a service group takes a signal and shuts every service down gracefully
    .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", exact: "2.13.0"),
    // the programs that the tests start, and AcceptanceTests alone takes it. ProcessRunner, by which checks/ starts its own,
    // takes a program's input as the path of a file and gives what it wrote once it ended: these tests hold an input open and
    // close it, and read a log as it comes
    .package(url: "https://github.com/swiftlang/swift-subprocess.git", exact: "1.0.3"),
  ],
  targets: [
    // How a path stands in a command that a refusal names, apart from its users, as Deployment takes nothing else
    .target(name: "ShellWord", swiftSettings: strict),
    .target(
      name: "NotesStore",
      dependencies: [
        "ShellWord",
        .product(name: "OneSQLite", package: "one-sqlite"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: strict),
    .target(
      name: "NotesHTTP",
      dependencies: [
        "NotesStore", .product(name: "HummingbirdCore", package: "hummingbird"),
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
        .product(name: "UnixSignals", package: "swift-service-lifecycle"),
      ],
      swiftSettings: strict),
    // The deployed program's words and the values it is deployed with, apart from it: the tests start no program whose words
    // come to those values
    .target(name: "Deployment", dependencies: ["ShellWord"], swiftSettings: strict),
    .executableTarget(
      name: "notes",
      dependencies: [
        "CBuild", "Deployment", "NotesHTTP", "NotesStore",
        .product(name: "Logging", package: "swift-log"),
        .product(name: "NIOPosix", package: "swift-nio"),
      ],
      swiftSettings: strict),
    // What the binary says it was built from: a C macro carries a string from the build's environment, which no
    // Swift setting does, so a release is stamped without a tracked file edited
    .target(
      name: "CBuild",
      cSettings: [
        .define("NOTES_REVISION", to: "\"\(Context.environment["NOTES_REVISION"] ?? "dev")\"")
      ]),
    // The server as a program for another machine's test: a port the system picks, and a database that it makes where
    // none is. The app's rehearsal (NotesCore's EndToEndTests) starts it
    .executableTarget(
      name: "RehearsalServer",
      dependencies: [
        "NotesHTTP", "NotesStore", "ShellWord", .product(name: "Logging", package: "swift-log"),
        .product(name: "NIOPosix", package: "swift-nio"),
      ],
      path: "Sources/RehearsalServer",
      swiftSettings: strict),
    .target(
      name: "ServerTestSupport",
      dependencies: [
        "NotesStore", .product(name: "OneSQLite", package: "one-sqlite"),
        .product(name: "Logging", package: "swift-log"),
      ],
      path: "Tests/ServerTestSupport", swiftSettings: strict),
    .testTarget(
      name: "NotesStoreTests",
      dependencies: [
        "NotesStore", "ServerTestSupport", .product(name: "OneSQLite", package: "one-sqlite"),
        .product(name: "OneSQLiteTesting", package: "one-sqlite"),
        .product(name: "Logging", package: "swift-log"),
      ],
      swiftSettings: strict),
    .testTarget(
      name: "DeploymentTests", dependencies: ["Deployment"], swiftSettings: strict),
    .testTarget(
      name: "AcceptanceTests",
      dependencies: [
        "Deployment", "NotesHTTP", "NotesStore", "ServerTestSupport",
        .product(name: "OneSQLite", package: "one-sqlite"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "UnixSignals", package: "swift-service-lifecycle"),
        .product(name: "Subprocess", package: "swift-subprocess"),
      ],
      swiftSettings: strict),
  ]
)
