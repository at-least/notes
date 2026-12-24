import Synchronization
import Testing

@testable import NotesSyncTestSupport

@Suite struct TemporaryFolderTests {
  @Test func aTestThatFindsNoPlaceBeginsOnceOneIsGivenBack() async {
    let places = Places(1)
    await places.take()
    let hasBegun = Mutex(false)
    await withTaskGroup { group in
      group.addTask {
        await places.take()
        hasBegun.withLock { $0 = true }
      }
      while await places.waitingCount == 0, !hasBegun.withLock({ $0 }) { await Task.yield() }
      #expect(!hasBegun.withLock { $0 }, "two tests ran in one place")
      await places.giveBack()
    }
    #expect(hasBegun.withLock { $0 })
  }

  @Test(.temporaryFolder) func aSecondFolderForOneTestIsRefusedAndNotWaitedFor() async throws {
    let test = try #require(Test.current)
    await #expect(throws: TwoTemporaryFolders.self) {
      try await TemporaryFolderTrait().provideScope(for: test, testCase: nil) {}
    }
  }
}
