#if DEBUG
  /// What started a Debug build, as its launch arguments say. A Release build has none of it.
  enum DebugLaunch: Equatable, Sendable {
    /// No test's flag: the person's own store, and a server over the network.
    case person
    /// A UI test: a store of the test's own, and the fake server.
    case uiTest(UITestHooks)
    /// The process the unit tests are loaded into, which opens no store and asks no server.
    case unitTestHost
    /// A UI test's flag without the store it is to use: opened as a person's, it would open their store, so it opens
    /// no store and asks no server, and its test fails for want of a screen.
    case uiTestWithoutStore

    var nameInTheLog: StaticString {
      switch self {
      case .person: "person"
      case .uiTest: "uiTest"
      case .unitTestHost: "unitTestHost"
      case .uiTestWithoutStore: "uiTestWithoutStore"
      }
    }

    /// Given by the test plan of the scheme Notes-iOS (app/Notes-iOS.xctestplan).
    private static let unitTestHostFlag = "-unit-test-host"

    /// With both flags it is the unit tests' host, which reaches the least.
    init(launchArguments arguments: [String]) {
      if arguments.contains(Self.unitTestHostFlag) {
        self = .unitTestHost
      } else if let hooks = UITestHooks(launchArguments: arguments) {
        self = .uiTest(hooks)
      } else if arguments.contains(where: { $0.hasPrefix("-uitest-") }) {
        self = .uiTestWithoutStore
      } else {
        self = .person
      }
    }
  }

  /// Calls `ask` and again half a second later, until `isDone` says so or the task is cancelled.
  @MainActor
  func askUntil(_ isDone: () -> Bool, ask: () -> Void) async {
    // Once cancelled a sleep ends at once, and the loop would spin on the main actor
    while !Task.isCancelled, !isDone() {
      ask()
      try? await Task.sleep(for: .milliseconds(500))
    }
  }
#endif
