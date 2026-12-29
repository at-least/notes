import Deployment
import Foundation
import Logging
import NIOCore
import NIOPosix
import NotesHTTP
import NotesStore
import ServerTestSupport
import Subprocess
import Synchronization
import Testing
import UnixSignals

private func hasAWriteAheadLog(_ path: String) -> Bool {
  FileManager.default.fileExists(atPath: path + "-wal")
}

/// Runs what is given to it one piece after the other, in the order it was given.
private final class OneAtATime: TaskExecutor {
  private let queue = DispatchQueue(label: "notes.tests.one-at-a-time")

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    // A job is run once, and the executor outlives the run of it
    queue.async { unsafe job.runSynchronously(on: self.asUnownedTaskExecutor()) }
  }
}

/// A task of `wait`, cancelled once it waits: the cancel stands behind it on one executor, so it runs only after the task has
/// given that up, which `wait` is to do first where it waits.
private func cancelledOnceItWaits<T: Sendable>(_ wait: @escaping @Sendable () async throws -> T)
  async
  -> Task<T, any Error>
{
  let executor = OneAtATime()
  let task = Task(executorPreference: executor) { try await wait() }
  await withTaskExecutorPreference(executor) { task.cancel() }
  return task
}

/// Has SIGTERM come to a server's run as it begins to listen, and its listening socket closed by that stop before the run is asked
/// for the port. The run is given this as its executor and its log lines come here, as the framework's say how far it is:
/// 1. at the line by which the socket is bound the signal is sent, and the run stands still until the stop has reached the server;
/// 2. once the server may be stopped, nothing more of the run is begun. The stop is a task of the framework's own, which runs
///    elsewhere;
/// 3. once the stop has ended, and the event loop has taken the address from the closed channel, the run goes on.
///
/// It is for a process of its own, as the signal is to the whole process. Where the framework says one of the lines in other words,
/// the run stands still or `heldTheRun` is false.
private final class StopBeforeThePortIsRead: TaskExecutor, LogHandler {
  /// Not one after the other: what brings the stop to the server is the run's too, and goes on while the first line's is held
  private let queue = DispatchQueue(
    label: "notes.tests.stop-before-the-port-is-read", attributes: .concurrent)
  private let stopHasReachedTheServer = DispatchSemaphore(value: 0)
  private let held = Mutex(false)
  private let eventLoops: any EventLoopGroup
  private let lines: KeptLines

  init(on eventLoops: any EventLoopGroup, lines: KeptLines) {
    self.eventLoops = eventLoops
    self.lines = lines
  }

  var heldTheRun: Bool { held.withLock { $0 } }

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    // A job is run once, and the executor outlives the run of it
    queue.async { unsafe job.runSynchronously(on: self.asUnownedTaskExecutor()) }
  }

  func log(event: LogEvent) {
    let line = "\(event.message)"
    lines.logger(from: .trace).log(level: event.level, "\(line)")
    if line.hasPrefix("Server started and listening on ") {
      kill(getpid(), SIGTERM)
      stopHasReachedTheServer.wait()
    }
    switch line {
    case "Triggering graceful shutdown for service": stopHasReachedTheServer.signal()
    case "Server State: running":
      queue.suspend()
      held.withLock { $0 = true }
    // The loop takes the address away in the turn after the close, which stands before this one
    case "Server State: shutdown": eventLoops.next().execute { self.queue.resume() }
    default: break
    }
  }

  var logLevel: Logger.Level {
    get { .trace }
    set {}
  }

  var metadata: Logger.Metadata {
    get { [:] }
    set {}
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { nil }
    set {}
  }
}

extension ServerAcceptance {
  /// In a process of its own, as the program's `main` runs it: what this looks for ended the whole process by a trap.
  @Test func aStopThatClosesTheSocketBeforeItsPortIsReadEndsTheRunAsAnyOther() async throws {
    await #expect(processExitsWith: .success) {
      // The time limit of the suite does not end this process (tried 2026-12-29), so one that stands still ends itself, by SIGALRM
      alarm(50)
      try await withTemporaryFolder { folder in
        let path = folder.appendingPathComponent("notes.db").path
        try await makeNewDatabase(at: path, log: silentLog)
        let lines = KeptLines()
        try await withOneEventLoop { loop in
          let order = StopBeforeThePortIsRead(on: loop, lines: lines)
          try await withTaskExecutorPreference(order) {
            try await serveUntilStopped(
              databaseAt: path, newOneBy: newOneByCommand, host: "127.0.0.1", port: 0,
              builtFrom: nil, endsWithItsInput: false, on: loop,
              log: Logger(label: "test", factory: { _ in order }))
          }
          #expect(order.heldTheRun, "the run was not held, so this shows nothing")
        }
        let said = lines.take()
        #expect(
          said.contains {
            $0.hasPrefix("the listening socket was closed before its port was read, ")
          }, "\(said)")
        #expect(!said.contains { $0.hasPrefix("epoch ") }, "a port was told: \(said)")
        #expect(said.last?.hasPrefix("stopped after ") == true, "\(said)")
        #expect(!hasAWriteAheadLog(path), "the run ended and left its database open")
      }
    }
  }

  /// A program that is told to stop while it starts asks for the stop before its run began. Where that stop is lost, the run
  /// has no end, and the test ends at its limit.
  @Test func aStopAskedForBeforeTheRunBeganEndsTheRun() async throws {
    try await withTemporaryFolder { folder in
      let log = KeptLines().logger(from: .info)
      try await withStore(onANewDatabaseAt: folder.appendingPathComponent("notes.db").path) {
        store in
        let listening = try await listen(
          Server(store: store, epoch: .make(), now: wallClock, log: log), host: "127.0.0.1",
          port: 0,
          on: MultiThreadedEventLoopGroup.singleton, bounds: .served, logger: log, signals: [])
        await listening.stop()
        try await listening.run()
      }
    }
  }

  /// What swift-nio says of it names neither the address nor the port.
  @Test func aServerThatCannotListenNamesItsAddressAndItsPortAndHowToSeeWhoHasIt() async throws {
    try await withServer { served in
      let taken = try #require(served.client.baseURL.port)
      try await withTemporaryFolder { folder in
        let path = folder.appendingPathComponent("other.db").path
        try await makeNewDatabase(at: path, log: silentLog)
        // A port that is taken, for what the system refuses, and a name that no name server knows, its last dot there to keep
        // the machine's search domains from being put behind it. An address that the machine
        // does not have is no third: the system refuses it as it does the port, or not at all where net.ipv4.ip_nonlocal_bind
        // is 1, and the server then serves
        for host in ["127.0.0.1", "a.invalid."] {
          let error = await #expect(throws: (any Error).self) {
            try await serveUntilStopped(
              databaseAt: path, newOneBy: newOneByCommand, host: host, port: taken, builtFrom: nil,
              endsWithItsInput: false,
              on: MultiThreadedEventLoopGroup.singleton, log: silentLog)
          }
          let said = "\(try #require(error))"
          #expect(said.hasPrefix("cannot listen on \(host):\(taken): "), "\(said)")
          #expect(said.contains("`sudo ss -ltnp 'sport = :\(taken)'`"), "\(said)")
        }
      }
    }
  }

  /// The store is given to the server, and whoever opened it may still have a use for it.
  @Test func aRunThatEndedLeavesTheStoreItWasGivenOpen() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await withServer(newDatabase: path) { served in
        #expect(
          try await served.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).status == 200)
        try await served.stop()
        #expect(hasAWriteAheadLog(path), "the store was closed by the run")
      }
      #expect(!hasAWriteAheadLog(path), "the store was left open by whoever opened it")
    }
  }

  @Test func aRunEndsWithoutAnErrorOnItsSignal() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await withServer(newDatabase: path, signals: [.sigusr1]) { served in
        #expect(try await served.client.send("GET", "/healthz").status == 200)
        // To the process, as its unit's stop is, not to the calling thread: on Linux a thread-directed signal is ignored
        // where it lands (the signal's source made it SIG_IGN) and never reaches the thread waiting for it.
        kill(getpid(), SIGUSR1)
        try await theEnd(of: served.running)
      }
    }
  }

  /// The deployed server is stopped by its unit's signal: all it saved is then in the database's one file.
  @Test func aProgramStoppedByItsSignalEndsWithoutAnErrorAndClosesItsDatabase() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await makeNewDatabase(at: path, log: silentLog)
      try await ServerProgram.run(database: path) { program async throws in
        #expect(
          try await program.client.putNote(id: noteA, base: [:], blob: blobOf("v1")).status == 200)
        #expect(hasAWriteAheadLog(path), "the served database kept no -wal file")
        #expect(try await program.stop().status == 0)
        #expect(!hasAWriteAheadLog(path), "the program ended and left its database open")
      }
    }
  }

  /// A test process that is killed runs nothing of its own any more, but the system closes its end of the program's input.
  @Test func aProgramEndsWithItsInputWhereItsStartAskedForThat() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await makeNewDatabase(at: path, log: silentLog)
      try await ServerProgram.run(database: path) { program async throws in
        #expect(try await program.client.send("GET", "/healthz").status == 200)
        #expect(try await program.endInput().status == 0)
        #expect(!hasAWriteAheadLog(path), "the program ended and left its database open")
      }
    }
  }

  /// A closed input's number is taken by the first file the program opens, so what is read there is no input either.
  @Test(arguments: ["<&-", "< /"])
  func anInputThatCannotBeReadStopsAProgramAsItsEndDoes(redirection: String) async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await makeNewDatabase(at: path, log: silentLog)
      let program = try builtProgram(named: "notes", toStartWith: ["--trial", path])
      let run = try await ended([
        "sh", "-c", #"exec "$0" --trial "$1" "# + redirection, program.path, path,
      ])
      #expect(run.status == 0, "\(run.output)")
      #expect(run.output.contains(" the standard input could not be read: "), "\(run.output)")
      #expect(run.output.contains(" stopped after "), "\(run.output)")
      #expect(!hasAWriteAheadLog(path), "the program ended and left its database open")
    }
  }

  #if os(Linux)
    @Test func aProgramThatEndsWithItsInputKeepsNoneOfWhatComesOnIt() async throws {
      try await withTemporaryFolder { folder in
        let path = folder.appendingPathComponent("notes.db").path
        try await makeNewDatabase(at: path, log: silentLog)
        try await ServerProgram.run(database: path) { program async throws in
          #expect(try await program.client.send("GET", "/healthz").status == 200)
          let before = try program.peakMemory()
          try await program.write([UInt8](repeating: 0, count: 1 << 20), times: 256)
          let grown = try program.peakMemory() - before
          #expect(grown < 32 << 20, "256 MiB on its input, and its peak grew by \(grown) bytes")
          #expect(try await program.endInput().status == 0)
        }
      }
    }
  #endif

  /// Of this suite's own harness: the rehearsal's program without `--until-input-ends` serves on once its input is closed,
  /// so only the error of the write after that can end this.
  @Test func anErrorOfAnOrderToAProgramReachesItsTest() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("rehearsal.db").path
      let error = await #expect(throws: (any Error).self) {
        try await ServerProgram.run("notes-rehearsal", [path, "127.0.0.1"]) {
          program async throws in
          program.closeInput()
          try await program.write([0])
        }
      }
      let said = "\(try #require(error))"
      #expect(said.contains("finished"), "\(said)")
    }
  }

  /// Of this suite's own harness: nobody takes an order that is given once the program has ended.
  @Test func aWriteToAProgramThatHasEndedSaysHowItEnded() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("rehearsal.db").path
      try await ServerProgram.run("notes-rehearsal", [path, "127.0.0.1"]) {
        program async throws in
        #expect(try await program.stop().status == 0)
        let error = await #expect(throws: DidNot.self) { try await program.write([0]) }
        let said = error.map { "\($0)" } ?? ""
        #expect(said.contains("ended with 0 before its input was written, and logged: "), "\(said)")
        #expect(said.contains(" stopped after "), "the program's log: \(said)")
      }
    }
  }

  /// Of this suite's own harness. The rehearsal's program without `--until-input-ends` reads none of its input, so the first write
  /// waits once the pipe is full, and the second is not taken: the signal ends the program under both.
  @Test func aWriteThatWaitsAsTheProgramEndsSaysHowItEnded() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("rehearsal.db").path
      let (processes, process) = AsyncStream.makeStream(of: Int32.self)
      try await ServerProgram.run(
        "notes-rehearsal", [path, "127.0.0.1"], started: { process.yield($0) }
      ) { program async throws in
        let started = try #require(await processes.first { _ in true })
        // Each runs up to its wait before the next line does
        let writes = [1 << 20, 1].map { bytes in
          Task.immediate { try await program.write([UInt8](repeating: 0, count: bytes)) }
        }
        #expect(kill(started, SIGTERM) == 0)
        for write in writes {
          let error = await #expect(throws: DidNot.self) { try await theEnd(of: write) }
          let said = error.map { "\($0)" } ?? ""
          #expect(
            said.contains("ended with 0 before its input was written, and logged: "), "\(said)")
        }
      }
    }
  }

  /// Of this suite's own harness: the two ways in which a write meets the end of the program, each made to come alone.
  @Test(arguments: [
    // Its input has no reader any more, and it goes on, so nothing but the pipe says it
    "exec <&-; echo ready; exec sleep 60",
    // What it started holds its input open and reads none of it, so nothing but its end says it. The shell gives what it starts
    // in the background an empty input, so it is held by a third descriptor
    "exec 3<&0; sleep 60 >&- & echo ready",
  ])
  func anInputThatNobodyReadsTakesNotAll(_ script: String) async throws {
    _ = aPipeNobodyReadsIsAnError
    let ended = try await Subprocess.run(
      .name("sh"), arguments: ["-c", script], platformOptions: endedWhenCancelled,
      input: .inputWriter, output: .sequence, error: .discarded
    ) { execution in
      var said = execution.standardOutput.makeAsyncIterator()
      _ = try await said.next()
      let tookAll = try await execution.standardInputWriter.takesAll(
        of: [UInt8](repeating: 0, count: 1 << 20))
      try execution.send(signal: .kill, toProcessGroup: true)
      return tookAll
    }
    #expect(!ended.closureResult, "all was written, and nobody read it")
  }

  /// Of this suite's own harness. It starts nothing: on the day the refusal is gone, a start would be the deployed server's.
  @Test func noTestIsGivenAProgramToStartWithWordsThatComeToTheDeployedDatabaseOrPort() throws {
    let deployed = try #require(Words([]))
    for words in [[], ["make-new-database"]] {
      let refusal = try #require(refusalToStart("notes", with: words), "\(words) may start notes")
      #expect(refusal.contains(" come to \(deployed.database) and the port \(deployed.port), "))
      #expect("the program was given to start with \(words)") {
        try builtProgram(named: "notes", toStartWith: words)
      } throws: { error in
        "\(error)".contains(refusal)
      }
    }
    for words in [["--trial", "/a.db"], ["make-new-database", "--trial", "/a.db"]] {
      #expect(refusalToStart("notes", with: words) == nil)
    }
    #expect(refusalToStart("notes-rehearsal", with: []) == nil)
    #expect(refusalToStart("notes-rehearsal", with: ["/a.db", "127.0.0.1"]) == nil)
    // It would make its database there, where none is
    let ofTheRehearsal = try #require(
      refusalToStart("notes-rehearsal", with: [deployed.database, "127.0.0.1"]),
      "notes-rehearsal may start with the deployed database")
    #expect(ofTheRehearsal.contains(" hold the deployed server's database, \(deployed.database): "))
  }

  /// Of this suite's own harness: a test waits for this line, and a server that says it in other words serves on and says no
  /// other.
  @Test func theLineByWhichAProgramListensIsTheOneAfterTheFrameworksWhateverItSays() {
    let before = "info notes: [NotesStore] opened the database at /a.db\n"
    let frameworks = "info notes: [HummingbirdCore] Server started and listening on 127.0.0.1:1\n"
    #expect(ownLineOfListening(in: before) == nil)
    #expect(ownLineOfListening(in: before + frameworks) == nil)
    #expect(ownLineOfListening(in: before + frameworks + "info notes: serv") == nil)
    for own in ["info notes: [NotesHTTP] serving at 1", "epoch 9f listening on 127.0.0.1:1", ""] {
      #expect(ownLineOfListening(in: before + frameworks + own + "\nlater\n") == own[...])
    }
    #expect(ownLineOfListening(in: before + "epoch 9f listening on 127.0.0.1:1\n") != nil)
  }

  private func isThere(_ process: Int32) -> Bool { kill(process, 0) == 0 }

  /// Of this suite's own harness: the test is cancelled once the program runs, whether that has said its port by then or not.
  @Test func aProgramWhoseStartIsCancelledIsEnded() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      try await makeNewDatabase(at: path, log: silentLog)
      let (processes, process) = AsyncStream.makeStream(of: Int32.self)
      let start = Task {
        defer { process.finish() }
        try await ServerProgram.run(
          database: path,
          started: {
            process.yield($0)
            while !Task.isCancelled { await Task.yield() }
          }
        ) { _ in
          Issue.record(
            "ServerProgram.run ran its test after it was cancelled in `started`, wanted CancellationError before"
          )
        }
      }
      let started = await processes.first { _ in true }
      // Where none came, the start says why
      if started == nil { try await theEnd(of: start) }
      let program = try #require(started)
      start.cancel()
      await #expect(throws: CancellationError.self) { try await theEnd(of: start) }
      #expect(!isThere(program), "the program was left running")
    }
  }

  /// Of this suite's own harness: a test cancelled while its server starts leaves no server over the
  /// folder it removes.
  @Test func aServerWhoseStartIsCancelledIsStopped() async throws {
    try await withTemporaryFolder { folder in
      let path = folder.appendingPathComponent("notes.db").path
      let lines = KeptLines()
      try await withStore(onANewDatabaseAt: path) { store in
        let start = Task {
          while !Task.isCancelled { await Task.yield() }
          _ = try await serve(store: store, databasePath: path, lines: lines)
        }
        start.cancel()
        await #expect(throws: CancellationError.self) { try await theEnd(of: start) }
      }
      let logged = lines.take()
      let said = logged.compactMap { $0.firstMatch(of: /listening on 127\.0\.0\.1:(\d+)$/)?.1 }
        .first
      let port = try #require(said.flatMap { Int($0) }, "the port it had: \(logged)")
      #expect(throws: DidNot.self, "a server still listens on \(port)") {
        try RawConnection(host: "127.0.0.1", port: port).end()
      }
    }
  }

  /// Of this suite's own harness: the server owes the connection nothing and keeps it for minutes, so only the cancellation
  /// ends the read. A read that returns has ended its thread.
  @Test func aReadThatWaitsWhenItsTestIsCancelledEnds() async throws {
    try await withServer { served in
      let connection = try RawConnection(
        host: "127.0.0.1", port: try #require(served.client.baseURL.port))
      defer { connection.end() }
      let read = await cancelledOnceItWaits { try await connection.readSomeOrTheClose() }
      await #expect(throws: CancellationError.self) { try await theEnd(of: read) }
    }
  }

  /// Of this suite's own harness: what a test waits for may go on for good, and its time limit does no more
  /// than cancel the test.
  @Test func aWaitForATaskThatGoesOnEndsWhenItsTestIsCancelled() async throws {
    let (nothing, end) = AsyncStream.makeStream(of: Void.self)
    defer { end.finish() }
    let goesOn = Task<Void, any Error> { for await _ in nothing {} }
    let wait = await cancelledOnceItWaits { try await theEnd(of: goesOn) }
    // Where the wait goes on all the same, the test's limit ends what it waits for, so that this fails and does not hang
    await withTaskCancellationHandler {
      _ = await #expect(throws: CancellationError.self) { try await theEnd(of: wait) }
    } onCancel: {
      end.finish()
    }
  }

  /// Of this suite's own harness: the server owes an answer to a request that never comes whole, and its stop would wait ten minutes for it.
  @Test func aServerThatItsStopDoesNotEndIsEndedOnceItsTestIsCancelled() async throws {
    let bounds = ConnectionBounds(
      longestIdle: .seconds(600), most: 64, longestStop: .seconds(600))
    let (stops, stop) = AsyncStream.makeStream(of: Void.self)
    let test = Task {
      defer { stop.finish() }
      try await withOneEventLoop { loop in
        try await withServer(on: loop, bounds: bounds) { served in
          let client = try RawConnection(
            host: "127.0.0.1", port: try #require(served.client.baseURL.port))
          defer { client.end() }
          let head =
            "PUT /v1/notes/\(noteA) HTTP/1.1\r\nHost: localhost\r\nContent-Length: 9\r\n\r\n"
          try await client.send(Data(head.utf8))
          try await waitUntilTheServerHasReadWhatWasSent(served)
          stop.yield()
          try await served.stop()
        }
      }
    }
    for await _ in stops { break }
    test.cancel()
    try await theEnd(of: test)
  }

  /// Of this suite's own harness: the hold waits for the writer, which the one around it has, and is cancelled: it is to end once it had the writer.
  @Test func aHoldOfTheWriterCancelledBeforeItHadItEnds() async throws {
    try await withServer { served in
      var cancelled: Task<Void, any Error>?
      try await withTheWriterHeld(of: served) { _ in
        let hold = Task {
          try await withTheWriterHeld(of: served) { _ in
            Issue.record(
              "withTheWriterHeld ran its test after it was cancelled in its wait for the writer, wanted CancellationError before"
            )
          }
        }
        hold.cancel()
        cancelled = hold
      }
      let hold = try #require(cancelled)
      await #expect(throws: CancellationError.self) { try await theEnd(of: hold) }
      #expect(
        try await served.client.putNote(id: noteA, base: [:], blob: blobOf("x")).status == 200)
    }
  }

  private struct RunEnded: Error {}

  /// `served`, its run one that ended in an error.
  private func withARunThatFailed(_ served: Served) -> Served {
    Served(
      client: served.client, databasePath: served.databasePath, lines: KeptLines(),
      listening: served.listening, running: Task { throw RunEnded() })
  }

  @Test func aTestWhoseServersRunEndedInAnErrorFailsWithIt() async throws {
    try await withServer { served in
      await #expect(throws: RunEnded.self) {
        try await withARunThatFailed(served).stopped { _ in }
      }
    }
  }

  @Test func aTestsOwnErrorIsThrownAndItsServersIsRecordedBesideIt() async throws {
    struct OfTheTest: Error {}
    try await withServer { served in
      await withKnownIssue {
        await #expect(throws: OfTheTest.self) {
          try await withARunThatFailed(served).stopped { _ in throw OfTheTest() }
        }
      } matching: { issue in
        issue.comments.contains { $0.rawValue.contains("RunEnded()") }
      }
    }
  }
}
