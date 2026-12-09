import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import NotesSyncTestSupport
import Testing

@Test(.enabled(if: ProcessInfo.processInfo.environment["NOTES_E2E"] == "1", "rehearsal: run with NOTES_E2E=1"))
func twoDevicesSyncThroughLabServer() async throws {

    let runID = UUID().uuidString.prefix(8)
    let remote = "/tmp/notes-e2e-\(runID)"
    let log = "/tmp/notes-e2e-\(runID).log"
    var serverPID: String?

    defer {
        let kill = serverPID.map { "kill \($0) 2>/dev/null;" } ?? ""
        _ = try? runCommand("/usr/bin/ssh", arguments: ["lab", "\(kill) rm -rf \(remote) \(log)"], label: "cleanup")
    }

    try runCommand(
        "/usr/bin/rsync", arguments: ["-a", "--delete", "/Volumes/projects/notes/server/", "lab:\(remote)/"], label: "rsync"
    )
    // The server takes no address and no path: its test binary's TestServeForTheRehearsal serves a database in its
    // working directory on a port the system picks, and logs the port.
    try runCommand(
        "/usr/bin/ssh", arguments: ["lab", "cd \(remote) && go test -c -tags rehearsal -o notes-rehearsal ."],
        label: "go test -c"
    )
    // A subshell that execs, not `cd … && nohup … &`: that backgrounds the whole list, and a bash subshell holds the
    // ssh channel's stdout, so the ssh client never returns.
    let started = try runCommand(
        "/usr/bin/ssh",
        arguments: [
            "lab",
            "( cd \(remote) && exec ./notes-rehearsal -test.run '^TestServeForTheRehearsal$' -test.timeout 0"
                + " >\(log) 2>&1 </dev/null ) & echo $!",
        ],
        label: "start server"
    )
    serverPID = started.trimmingCharacters(in: .whitespacesAndNewlines)

    var port: Int?
    for _ in 0..<30 {
        let listening = try? runCommand(
            "/usr/bin/ssh", arguments: ["lab", "grep -o 'listening on .*' \(log)"], label: "read the port")
        port = listening.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").last ?? "") }
        if port != nil { break }
        try await Task.sleep(nanoseconds: 1_000_000_000)
    }
    let servedPort = try #require(port, "the server logged no port")
    let baseURL = try #require(URL(string: "http://100.88.226.90:\(servedPort)"))
    try runCommand(
        "/usr/bin/curl", arguments: ["-fsS", "-m", "5", baseURL.appendingPathComponent("healthz").absoluteString],
        label: "healthz"
    )

    let api = URLSessionNotesAPI(baseURL: baseURL)
    let key = NotesCrypto.generateMasterKey()
    let keyringData = try makeKeyringData(key: key, password: "e2e password 12")
    #expect(try await api.putKeyring(baseVersion: 0, blob: keyringData) == .applied(version: 1))

    func makeDevice() throws -> (store: LocalStore, sync: Sync) {
        let store = try LocalStore(path: FileManager.default.temporaryDirectory.appendingPathComponent("e2e-\(UUID()).sqlite3"))
        let sync = Sync(
            store: store, api: api, locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent, masterKey: { key })
        return (store, sync)
    }
    let deviceA = try makeDevice()
    let deviceB = try makeDevice()

    let id = UUID().uuidString.lowercased()
    try deviceA.store.createNote(id: id, text: "hello from A", now: 1)
    #expect(await deviceA.sync.syncNow() == .idle)
    #expect(await deviceB.sync.syncNow() == .idle)
    #expect(try deviceB.store.notes().map(\.text) == ["hello from A" as String?])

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
