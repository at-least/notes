import Dispatch
import Foundation
import OneSQLite
import OneSQLiteTesting
import ServerTestSupport
import Testing

@testable import NotesStore

/// What the store comes to know of its database while another program holds the write lock.
enum MetUnderTheLock: CaseIterable {
  case nothing
  case lostFile
  case damage

  /// Makes it so, and returns the trouble that `watched` finds then. The files of `.damage` are sound again by then.
  fileprivate func happens(
    to made: DatabaseToDamage, in folder: URL, foundBy watched: WatchedDatabase
  ) async throws -> DatabaseTrouble? {
    switch self {
    case .nothing: break
    case .lostFile:
      try FileManager.default.moveItem(
        at: folder.appendingPathComponent("notes.db"), to: folder.appendingPathComponent("away.db"))
    case .damage: try await made.isDamagedForACallThatTellsNobody(.logCut, of: watched)
    }
    return await watched.trouble()
  }

  /// Whether `trouble` is what is so: a file that is still lost is not told as one that is back.
  fileprivate func isSaid(by trouble: DatabaseTrouble?) -> Bool {
    switch (self, trouble) {
    case (.nothing, nil): true
    case (.lostFile, .lost(let files)): files.map(\.loss) == [.missing]
    case (.damage, .damaged): code(ofDamageIn: trouble) == Damage.logCut.rawValue
    default: false
    }
  }
}

/// Runs `test` while a connection of its own holds the write lock of the database at `path`.
private func whileAnotherHoldsTheWriteLock(
  ofDatabaseAt path: String, _ test: () async throws -> Void
) async throws {
  let other = try SQLiteDatabase(path: path, file: .mustExist)
  let (locks, lock) = AsyncStream.makeStream(of: Void.self)
  let testIsOver = DispatchSemaphore(value: 0)
  let holding = Task {
    // Where the lock is not given, the wait for it ends too
    defer { lock.finish() }
    try await other.write { _ in
      lock.finish()
      testIsOver.wait()
    }
  }
  for await _ in locks {}
  let ended: Result<Void, any Error>
  do { ended = .success(try await test()) } catch { ended = .failure(error) }
  testIsOver.signal()
  let held = await holding.result
  await other.closeGivingUpLostFiles()
  try held.get()
  try ended.get()
}

/// How `write` ended: nil where it was confirmed.
private func errorOf(_ write: () async throws -> Void) async -> (any Error)? {
  do {
    try await write()
    return nil
  } catch { return error }
}

/// The error alone does not show that the write never came to the lock: one that waited for it to the end is told the same. So the
/// time is held too, against the `busyTimeout`, which such a write spends in full.
@Test(arguments: [MetUnderTheLock.lostFile, .damage])
func aWriteCalledOnceTroubleIsKnownIsRefusedWithoutAWaitForTheLock(met: MetUnderTheLock)
  async throws
{
  try await withTemporaryFolder { folder in
    let made = try await DatabaseToDamage(in: folder)
    let watched = WatchedDatabase(made.database)
    let path = folder.appendingPathComponent("notes.db").path
    try await whileAnotherHoldsTheWriteLock(ofDatabaseAt: path) {
      let found = try await met.happens(to: made, in: folder, foundBy: watched)
      #expect(met.isSaid(by: found), "\(String(describing: found))")
      let called = ContinuousClock.now
      let error = await errorOf {
        try await watched.write { _, _ in
          _ = Issue.record("write(_:) ran its body once \(met) was known, wanted it refused before")
        }
      }
      let took = ContinuousClock.now - called
      guard case .notWritten(let trouble)? = error as? StoreError else {
        Issue.record(
          "write(_:), called once \(met) was known, ended in \(String(describing: error)) after \(took), wanted StoreError.notWritten"
        )
        return
      }
      #expect(met.isSaid(by: trouble), "\(trouble)")
      #expect(took < made.database.busyTimeout, "it waited for the lock")
    }
    await made.database.closeGivingUpLostFiles()
  }
}

/// The lock is held past the write's end, so that it ends by the `busyTimeout`. With nothing known that is told as the lock it is.
@Test(arguments: MetUnderTheLock.allCases)
func aWriteThatWaitsForTheLockAsTheTroubleIsMetEndsInTheTrouble(met: MetUnderTheLock) async throws {
  try await withTemporaryFolder { folder in
    let made = try await DatabaseToDamage(in: folder, busyTimeout: .seconds(2))
    let watched = WatchedDatabase(made.database)
    let path = folder.appendingPathComponent("notes.db").path
    try await whileAnotherHoldsTheWriteLock(ofDatabaseAt: path) {
      let called = ContinuousClock.now
      let write = try await callWaitingForALock {
        try await watched.write { _, _ in
          _ = Issue.record(
            "write(_:) ran its body while another connection held the write lock, wanted it to wait"
          )
        }
      }
      let found = try await met.happens(to: made, in: folder, foundBy: watched)
      #expect(met.isSaid(by: found), "\(String(describing: found))")
      let metAfter = ContinuousClock.now - called
      let error = await errorOf { try await write.value }
      try #require(
        metAfter < made.database.busyTimeout,
        "this machine was too slow for the order: the write's wait was over before the trouble was met"
      )
      switch error {
      case SQLiteError.busy?: #expect(met == .nothing, "a lock is named in place of the trouble")
      case StoreError.notWritten(let trouble)?: #expect(met.isSaid(by: trouble), "\(trouble)")
      default:
        Issue.record(
          "write(_:), waiting for the lock as \(met) was met, ended in \(String(describing: error)), wanted SQLiteError.busy or StoreError.notWritten"
        )
      }
    }
    await made.database.closeGivingUpLostFiles()
  }
}

@Test func aWriteCancelledInItsWaitForTheLockEndsInTheCancellationWhateverIsKnown() async throws {
  try await withTemporaryFolder { folder in
    let made = try await DatabaseToDamage(in: folder)
    let watched = WatchedDatabase(made.database)
    let path = folder.appendingPathComponent("notes.db").path
    try await whileAnotherHoldsTheWriteLock(ofDatabaseAt: path) {
      let write = try await callWaitingForALock {
        try await watched.write { _, _ in
          _ = Issue.record(
            "write(_:) ran its body while another connection held the write lock, wanted it to wait until it was cancelled"
          )
        }
      }
      let met = MetUnderTheLock.lostFile
      let found = try await met.happens(to: made, in: folder, foundBy: watched)
      #expect(met.isSaid(by: found), "\(String(describing: found))")
      write.cancel()
      await #expect(throws: CancellationError.self) { try await write.value }
    }
    await made.database.closeGivingUpLostFiles()
  }
}
