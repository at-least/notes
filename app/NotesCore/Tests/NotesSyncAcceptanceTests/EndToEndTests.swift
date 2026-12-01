import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

/// End-to-end: a real Go server on lab, two Sync instances with separate
/// LocalStores.
///
/// The ordinary gate stays hermetic: without NOTES_E2E=1 the trait skips
/// the test — reported as skipped, never as a green pass.
@Test(.enabled(if: ProcessInfo.processInfo.environment["NOTES_E2E"] == "1", "rehearsal: run with NOTES_E2E=1"))
func twoDevicesSyncThroughLabServer() async throws {

    let runID = UUID().uuidString.prefix(8)
    let remote = "/tmp/notes-e2e-\(runID)"
    let log = "/tmp/notes-e2e-\(runID).log"
    var serverPID: String?

    var port = 0
    for candidate in stride(from: 24_000, to: 25_000, by: 7) {
        // A port is taken when the probe to it succeeds.
        if (try? runCommand("/usr/bin/ssh", arguments: ["lab", "exec 3<>/dev/tcp/127.0.0.1/\(candidate)"], label: "port probe"))
            == nil
        {
            port = candidate
            break
        }
    }
    try #require(port > 0, "no free port found on lab")

    defer {
        let kill = serverPID.map { "kill \($0) 2>/dev/null;" } ?? ""
        _ = try? runCommand("/usr/bin/ssh", arguments: ["lab", "\(kill) rm -rf \(remote) \(log)"], label: "cleanup")
    }

    try runCommand(
        "/usr/bin/rsync", arguments: ["-a", "--delete", "/Volumes/projects/notes/server/", "lab:\(remote)/"], label: "rsync"
    )
    try runCommand("/usr/bin/ssh", arguments: ["lab", "cd \(remote) && go build -o notes-server ."], label: "go build")
    // The exec form matters: `cd … && nohup … &` backgrounds the whole list,
    // so a bash subshell holds the ssh channel's stdout while it waits for
    // the server and the ssh client never returns. With exec the subshell
    // becomes the server itself (its fds fully redirected) and ssh closes at
    // once.
    let started = try runCommand(
        "/usr/bin/ssh",
        arguments: [
            "lab",
            "( exec \(remote)/notes-server -db \(remote)/notes.db -addr 100.88.226.90:\(port) >\(log) 2>&1 </dev/null ) & echo $!",
        ],
        label: "start server"
    )
    serverPID = started.trimmingCharacters(in: .whitespacesAndNewlines)

    let baseURL = try #require(URL(string: "http://100.88.226.90:\(port)"))
    var up = false
    for _ in 0..<30 {
        if (try? runCommand(
            "/usr/bin/curl", arguments: ["-fsS", "-m", "2", baseURL.appendingPathComponent("healthz").absoluteString],
            label: "healthz"
        )) != nil {
            up = true
            break
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
    }
    try #require(up, "the server did not come up on port \(port)")

    let api = URLSessionNotesAPI(baseURL: baseURL)
    let key = NotesCrypto.generateMasterKey()
    let keyringData = try makeKeyringData(key: key, password: "e2e password 12")
    #expect(try await api.putKeyring(baseVersion: 0, blob: keyringData) == .applied(version: 1))

    func makeDevice() throws -> (store: LocalStore, sync: Sync) {
        let store = try LocalStore(path: FileManager.default.temporaryDirectory.appendingPathComponent("e2e-\(UUID()).sqlite3"))
        return (store, Sync(store: store, api: api, masterKey: { key }))
    }
    let deviceA = try makeDevice()
    let deviceB = try makeDevice()

    let id = UUID().uuidString.lowercased()
    try deviceA.store.createNote(id: id, text: "hello from A", now: 1)
    #expect(await deviceA.sync.syncNow() == .idle)
    #expect(await deviceB.sync.syncNow() == .idle)
    #expect(try deviceB.store.notes().map(\.text) == ["hello from A" as String?])

    // Both edit the same note offline; A syncs first and wins the race:
    // B gets a conflict copy and keeps its text.
    try deviceA.store.setText(id: id, text: "A text", now: 2)
    try deviceB.store.setText(id: id, text: "B text", now: 3)
    #expect(await deviceA.sync.syncNow() == .idle)
    #expect(await deviceB.sync.syncNow() == .idle)
    #expect(await deviceB.sync.syncNow() == .idle)
    #expect(await deviceA.sync.syncNow() == .idle)

    let textsA = Set(try deviceA.store.notes().compactMap(\.text))
    let textsB = Set(try deviceB.store.notes().compactMap(\.text))
    #expect(textsA == textsB)
    #expect(textsA.contains("B text"))
    #expect(textsA.contains { $0.hasPrefix("Conflicted copy of “B text”, ") && $0.contains("A text") })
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
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    let out = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let err = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw CommandError(label: label, status: process.terminationStatus, output: err + out)
    }
    return out
}
