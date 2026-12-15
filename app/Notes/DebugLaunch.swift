#if DEBUG
  /// What started a Debug build, as its launch arguments say. A Release build has none of it.
  enum DebugLaunch: Equatable, Sendable {
    /// No test's flag: the person's own store, and the real server.
    case person
    /// A UI test: a store of the test's own, and the fake server.
    case uiTest(UITestHooks)
    /// The process the unit tests are loaded into, which opens no store and asks no server.
    case unitTestHost

    /// Given by the test action of the scheme Notes-iOS (app/project.yml).
    private static let unitTestHostFlag = "-unit-test-host"

    /// With both flags it is the unit tests' host, which reaches the least.
    init(launchArguments arguments: [String]) {
      if arguments.contains(Self.unitTestHostFlag) {
        self = .unitTestHost
      } else if let hooks = UITestHooks(launchArguments: arguments) {
        self = .uiTest(hooks)
      } else {
        self = .person
      }
    }
  }
#endif
