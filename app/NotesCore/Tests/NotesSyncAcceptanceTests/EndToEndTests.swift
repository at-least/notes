import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

@Test(
  .temporaryFolder,
  .enabled(
    if: ProcessInfo.processInfo.environment["NOTES_E2E"] == "1", "rehearsal: run with NOTES_E2E=1"))
func twoDevicesSyncThroughBossServer() async throws {
  let runID = UUID().uuidString.prefix(8)
  let remote = "/tmp/notes-e2e-\(runID)"
  let log = "/tmp/notes-e2e-\(runID).log"
  var serverPID: String?

  defer {
    let kill = serverPID.map { "kill \($0) 2>/dev/null;" } ?? ""
    _ = try? runCommand(
      "/usr/bin/ssh", arguments: ["boss", "\(kill) rm -rf \(remote) \(log)"], label: "cleanup")
  }

  // The server of the checkout this file was compiled in, which lies in app/NotesCore/Tests/NotesSyncAcceptanceTests
  let checkout = (0..<5).reduce(URL(filePath: #filePath)) { place, _ in
    place.deletingLastPathComponent()
  }
  let server = checkout.appending(path: "server/").path(percentEncoded: false)
  try runCommand(
    "/usr/bin/rsync",
    arguments: ["-a", "--delete", "--exclude", ".build", server, "boss:\(remote)/"],
    label: "rsync"
  )
  // The folder SwiftPM builds into differs by toolchain, so the build is asked where it put the binary.
  try runCommand(
    "/usr/bin/ssh", arguments: ["boss", "cd \(remote) && swift build --product notes-rehearsal"],
    label: "swift build"
  )
  let built = try runCommand(
    "/usr/bin/ssh",
    arguments: ["boss", "cd \(remote) && swift build --product notes-rehearsal --show-bin-path"],
    label: "find the binary")
  let binary = built.trimmingCharacters(in: .whitespacesAndNewlines) + "/notes-rehearsal"
  // A subshell that execs, not `cd … && nohup … &`: that backgrounds the whole list, and a bash subshell holds the
  // ssh channel's stdout, so the ssh client never returns.
  let started = try runCommand(
    "/usr/bin/ssh",
    arguments: [
      "boss",
      "( cd \(remote) && exec \(binary) rehearsal.db"
        + " >\(log) 2>&1 </dev/null ) & echo $!",
    ],
    label: "start server"
  )
  serverPID = started.trimmingCharacters(in: .whitespacesAndNewlines)

  var port: Int?
  for _ in 0..<30 {
    let listening = try? runCommand(
      "/usr/bin/ssh", arguments: ["boss", "grep -o 'listening on .*' \(log)"],
      label: "read the port"
    )
    port = listening.flatMap {
      Int($0.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").last ?? "")
    }
    if port != nil { break }
    try await Task.sleep(nanoseconds: 1_000_000_000)
  }
  let servedPort = try #require(port, "the server logged no port")
  let address = try runCommand(
    "/usr/bin/ssh", arguments: ["boss", "tailscale ip -4"], label: "ask the server's address"
  ).trimmingCharacters(in: .whitespacesAndNewlines)
  let baseURL = try #require(
    URL(string: "http://\(address):\(servedPort)"), "tailscale ip -4 on boss said '\(address)'")
  try runCommand(
    "/usr/bin/curl",
    arguments: ["-fsS", "-m", "5", baseURL.appendingPathComponent("healthz").absoluteString],
    label: "healthz"
  )

  let api = URLSessionNotesAPI(baseURL: baseURL)
  let key = NotesCrypto.makeMasterKey()
  let keyringData = try makeKeyringData(key: key, password: "e2e password 12")
  #expect(try await api.putKeyring(baseVersion: 0, blob: keyringData) == .applied)

  func makeDevice() async throws -> (store: LocalStore, sync: Sync) {
    let store = try await openStore(at: tempStoreURL("e2e"))
    let sync = Sync(
      store: store, api: api, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent,
      now: { testNow },
      masterKey: { key })
    return (store, sync)
  }
  let deviceA = try await makeDevice()
  let deviceB = try await makeDevice()

  let id = UUID().uuidString.lowercased()
  try await deviceA.store.createNote(id: id, text: "hello from A", now: 1)
  #expect(await deviceA.sync.syncNow() == .idle)
  #expect(await deviceB.sync.syncNow() == .idle)
  #expect(try await deviceB.store.notes().map(\.text) == ["hello from A" as String?])

  try await editNote(deviceA.store, id, to: "A text", now: 2)
  try await editNote(deviceB.store, id, to: "B text", now: 3)
  #expect(await deviceA.sync.syncNow() == .idle)
  #expect(await deviceB.sync.syncNow() == .idle)
  #expect(await deviceB.sync.syncNow() == .idle)
  #expect(await deviceA.sync.syncNow() == .idle)

  let textsA = try await Set(deviceA.store.notes().compactMap(\.text))
  let textsB = try await Set(deviceB.store.notes().compactMap(\.text))
  #expect(textsA == textsB)
  #expect(textsA.contains("B text"))
  #expect(
    textsA.contains { $0.hasPrefix("Conflicted copy of “B text”, ") && $0.contains("A text") })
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
