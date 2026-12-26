import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

/// The machine the rehearsal's server runs on, by the name that ssh knows it by: whoever starts the rehearsal names it.
private let serversHost = ProcessInfo.processInfo.environment["NOTES_E2E"]

@Test(
  .temporaryFolder,
  .enabled(
    if: serversHost != nil,
    "rehearsal: run with NOTES_E2E=<the machine the server is to run on>, as NOTES_E2E=worker1"))
func twoDevicesSyncThroughAServerOnAnotherMachine() async throws {
  let server = ServerOnAnotherMachine(host: try #require(serversHost))
  defer { server.remove() }
  try server.build()
  let api = try await server.start()
  let key = NotesCrypto.makeMasterKey()
  let keyringData = try makeKeyringData(key: key, password: "e2e password 12")
  let before = try await api.keyring()
  #expect(before.keyring == .absent)
  #expect(
    try await api.putKeyring(baseVersion: 0, blob: keyringData, epoch: before.epoch) == .applied)

  /// The device of `store`, whose sync asks the server at the address it has since its last start.
  func device(_ store: LocalStore, asking api: URLSessionNotesAPI) -> Device {
    Device(
      store: store,
      sync: Sync(
        store: store, api: api, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
        now: { testNow }, masterKey: { key }))
  }
  func sync(_ devices: Device...) async {
    for device in devices { #expect(await device.sync.syncNow() == .idle) }
  }
  var deviceA = device(try await openStore(at: tempStoreURL("e2e")), asking: api)
  var deviceB = device(try await openStore(at: tempStoreURL("e2e")), asking: api)

  let id = try await deviceA.write("hello from A", at: 1)
  await sync(deviceA, deviceB)
  #expect(try await deviceB.texts() == ["hello from A"])

  try await deviceA.edit(id, to: "A text", at: 2)
  try await deviceB.edit(id, to: "B text", at: 3)
  await sync(deviceA, deviceB, deviceB, deviceA)
  for device in [deviceA, deviceB] {
    #expect(try await device.texts() == ["B text", "copy: A text"])
    #expect(
      try await device.store.notes().contains {
        $0.text?.hasPrefix("Conflicted copy of “B text”, ") == true
      })
  }

  // The database goes back to a copy of it, as a restore on boss does (PLAN.md, "A database that goes back"), and each
  // device holds what it saved since
  let one = try await deviceA.write("one", at: 4)
  let two = try await deviceA.write("two", at: 5)
  let locked = try await deviceA.writeLocked("locked", under: "pw", at: 6)
  await sync(deviceA, deviceB)
  try server.stop()
  try server.copyTheDatabase()
  let between = try await server.start()
  deviceA = device(deviceA.store, asking: between)
  deviceB = device(deviceB.store, asking: between)
  try await deviceA.edit(one, to: "one, A", at: 7)
  _ = try await deviceA.write("made since the copy", at: 8)
  await sync(deviceA)
  try await deviceB.edit(two, to: "two, B", at: 9)
  try await deviceB.editLocked(locked, to: "locked, B", under: "pw", at: 10)
  await sync(deviceB)

  try server.stop()
  try server.putTheCopyBack()
  let restored = try await server.start()
  deviceA = device(deviceA.store, asking: restored)
  deviceB = device(deviceB.store, asking: restored)
  await sync(deviceA, deviceB, deviceA)
  for device in [deviceA, deviceB] {
    #expect(
      try await device.texts(lockedUnder: "pw") == [
        "B text", "copy: A text", "locked: locked, B", "made since the copy", "one, A", "two, B",
      ])
  }

  try await deviceA.edit(two, to: "two, B, and A", at: 11)
  await sync(deviceA, deviceB)
  #expect(try await deviceB.store.note(id: two)?.text == "two, B, and A")
  #expect(try await deviceB.store.notes().count == 6, "an edit after the restore made a copy")
}

/// The server of the checkout this file was compiled in, built and run on `host` in a folder of this run's own.
private final class ServerOnAnotherMachine {
  private static let database = "rehearsal.db"
  private let host: String
  private let folder = "/tmp/notes-e2e-\(UUID().uuidString.prefix(8))"
  private var log: String { "\(folder).log" }
  private var binary = ""
  private var pid: String?

  init(host: String) { self.host = host }

  func build() throws {
    // This file lies in app/NotesCore/Tests/NotesSyncAcceptanceTests of the checkout
    let checkout = (0..<5).reduce(URL(filePath: #filePath)) { place, _ in
      place.deletingLastPathComponent()
    }
    let server = checkout.appending(path: "server/").path(percentEncoded: false)
    try runCommand(
      "/usr/bin/rsync",
      arguments: ["-a", "--delete", "--exclude", ".build", server, "\(host):\(folder)/"],
      label: "rsync")
    try onHost("cd \(folder) && swift build --product notes-rehearsal", label: "swift build")
    // The folder SwiftPM builds into differs by toolchain, so the build is asked where it put the binary.
    let built = try onHost(
      "cd \(folder) && swift build --product notes-rehearsal --show-bin-path",
      label: "find the binary")
    binary = built + "/notes-rehearsal"
  }

  /// Each start takes a port the system picks, so what asks the server is made anew.
  func start() async throws -> URLSessionNotesAPI {
    // A subshell that execs, not `cd … && nohup … &`: that backgrounds the whole list, and a bash subshell holds the
    // ssh channel's stdout, so the ssh client never returns.
    pid = try onHost(
      "( cd \(folder) && exec \(binary) \(Self.database) >\(log) 2>&1 </dev/null ) & echo $!",
      label: "start server")
    var port: Int?
    for _ in 0..<30 {
      port = (try? onHost("grep -o 'listening on .*' \(log)", label: "read the port")).flatMap {
        Int($0.split(separator: ":").last ?? "")
      }
      if port != nil { break }
      try await Task.sleep(for: .seconds(1))
    }
    let servedPort = try #require(port, "the server logged no port")
    let address = try onHost("tailscale ip -4", label: "ask the server's address")
    let baseURL = try #require(
      URL(string: "http://\(address):\(servedPort)"), "tailscale ip -4 on \(host) said '\(address)'"
    )
    try runCommand(
      "/usr/bin/curl",
      arguments: ["-fsS", "-m", "5", baseURL.appendingPathComponent("healthz").absoluteString],
      label: "healthz")
    return URLSessionNotesAPI(baseURL: baseURL)
  }

  /// Returns once the server is gone: it closes its database before that.
  func stop() throws {
    guard let pid else { return }
    try onHost(
      "kill \(pid) && for n in $(seq 100); do kill -0 \(pid) 2>/dev/null || exit 0; sleep 0.1; done; "
        + "echo 'the server still runs 10 s after its SIGTERM' >&2; exit 1",
      label: "stop server")
    self.pid = nil
  }

  func copyTheDatabase() throws {
    try onHost(
      "cd \(folder) && mkdir copy && cp \(Self.database)* copy/", label: "copy the database")
  }

  func putTheCopyBack() throws {
    try onHost(
      "cd \(folder) && rm \(Self.database)* && cp copy/* .", label: "put the copy back")
  }

  func remove() {
    let kill = pid.map { "kill \($0) 2>/dev/null;" } ?? ""
    _ = try? onHost("\(kill) rm -rf \(folder) \(log)", label: "cleanup")
  }

  @discardableResult
  private func onHost(_ command: String, label: String) throws -> String {
    try runCommand("/usr/bin/ssh", arguments: [host, command], label: label)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

private struct CommandError: Error {
  let label: String
  let status: Int32
  let output: String
}

@discardableResult
private func runCommand(_ launchPath: String, arguments: [String], label: String) throws -> String {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: launchPath)
  process.arguments = arguments
  let stdout = Pipe()
  process.standardOutput = stdout
  // A file and no second pipe: a command that fills the one while the other is read never ends
  let errors = try tempStoreURL("stderr")
  try Data().write(to: errors)
  let stderr = try FileHandle(forWritingTo: errors)
  defer { try? stderr.close() }
  process.standardError = stderr
  try process.run()
  let out = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
  process.waitUntilExit()
  guard process.terminationStatus == 0 else {
    let err = String(decoding: try Data(contentsOf: errors), as: UTF8.self)
    throw CommandError(label: label, status: process.terminationStatus, output: err + out)
  }
  return out
}
