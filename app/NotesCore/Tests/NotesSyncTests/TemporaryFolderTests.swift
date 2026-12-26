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

  /// No place is free, as where each test that holds one waits for its second.
  @Test(.temporaryFolder) func aSecondFolderForOneTestIsRefusedAndNotWaitedFor() async throws {
    let test = try #require(Test.current)
    let places = Places(1)
    await places.take()
    let hasEnded = Mutex(false)
    await withTaskGroup { group in
      group.addTask {
        await #expect(throws: TwoTemporaryFolders.self) {
          try await TemporaryFolderTrait(places: places).provideScope(for: test, testCase: nil) {}
        }
        hasEnded.withLock { $0 = true }
      }
      while await places.waitingCount == 0, !hasEnded.withLock({ $0 }) { await Task.yield() }
      #expect(hasEnded.withLock { $0 }, "the second folder waited for a place")
      await places.giveBack()
    }
  }
}
