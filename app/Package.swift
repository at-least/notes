// swift-tools-version: 6.2
import PackageDescription

// The Mac app's code with no app around it, for the tests of what it alone does: `swift test` runs them in a process of
// its own, with no window on the screen. The apps themselves are built by project.yml.

// The settings that project.yml gives the apps and NotesCore/Package.swift its targets.
let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

// What the tests are not to reach is not there for them: the two files are in no target of this package.
// - NotesApp.swift has the folder of the user's own store, the real server's client and the app's start.
// - SystemKeychain.swift has the calls of the system's Keychain, which on a Mac is the login keychain of whoever is
//   signed in.
let outOfReach = ["Notes/NotesApp.swift", "Notes/SystemKeychain.swift"]

// The folder of both targets is `app`, as each takes a file of NotesCore's tests: SwiftPM warns of what else lies in it
// unless it is named.
let ofNeither = [
  "Notes-iOS.xctestplan", "Notes/Info.plist", "NotesCore/Package.resolved",
  "NotesCore/Package.swift",
  "NotesCore/Sources", "NotesCore/Tests/NotesCryptoTests",
  "NotesCore/Tests/NotesSyncAcceptanceTests",
  "NotesCore/Tests/NotesSyncTestSupport/CheapDerivations.swift",
  "NotesCore/Tests/NotesSyncTestSupport/Device.swift",
  "NotesCore/Tests/NotesSyncTestSupport/FakeNotesAPI.swift",
  "NotesCore/Tests/NotesSyncTestSupport/Helpers.swift",
  "NotesCore/Tests/NotesSyncTestSupport/ShownInTests.swift", "NotesCore/Tests/NotesSyncTests",
  "NotesTests/AppModelTests.swift", "NotesTests/AppShownInTests.swift",
  "NotesTests/DebugLaunchTests.swift",
  "NotesTests/DecisionsTests.swift", "NotesTests/FirstFocusTests.swift",
  "NotesTests/MarkdownTests.swift", "NotesTests/MasterKeychainTests.swift",
  "NotesTests/NotShownTests.swift", "NotesTests/ServerAddressTests.swift",
  "NotesTests/SystemLog.swift",
  "NotesTests/UITestHooksTests.swift", "UITests", "project.yml", "server-host.sh",
]

let passwordLiteral = "NotesCore/Tests/NotesSyncTestSupport/PasswordLiteral.swift"
let serverStandIn = "NotesCore/Tests/NotesSyncTestSupport/ServerStandIn.swift"
let temporaryFolder = "NotesCore/Tests/NotesSyncTestSupport/TemporaryFolder.swift"
let waiting = "NotesTests/Waiting.swift"

let package = Package(
  name: "NotesMac",
  // iOS's is named for the packages it takes alone: nothing here is built for it
  platforms: [.macOS(.v26), .iOS(.v26)],
  dependencies: [
    .package(path: "NotesCore")
  ],
  targets: [
    // Under the name of the Mac app's own module
    .target(
      name: "Notes",
      dependencies: [.product(name: "NotesCore", package: "NotesCore")],
      path: ".",
      exclude: ofNeither + outOfReach + [
        "NotesMacTests", passwordLiteral, temporaryFolder, waiting,
      ],
      sources: ["Notes", serverStandIn],
      swiftSettings: strict
    ),
    .testTarget(
      name: "NotesMacTests",
      dependencies: ["Notes", .product(name: "NotesCore", package: "NotesCore")],
      path: ".",
      exclude: ofNeither + ["Notes", serverStandIn],
      sources: ["NotesMacTests", passwordLiteral, temporaryFolder, waiting],
      swiftSettings: strict
    ),
  ]
)
