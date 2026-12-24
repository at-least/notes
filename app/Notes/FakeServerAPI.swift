import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync

#if DEBUG
  /// The server in the app's own process, for the UI tests and the app's unit tests: `ServerStandIn` answers, and this
  /// keeps it in a file that a test reads and rewrites.
  actor FakeServerAPI: NotesAPI {
    private var changesPageSize = ServerStandIn.pageSize

    /// The file: the server's fields, and beside them what a UI test's rewrite asks for, which the real server has not.
    private struct State: Codable {
      var server = ServerStandIn()
      var holdKeyringRead = false
      var holdKeyringPut = false
      var edits: [String: String] = [:]

      enum CodingKeys: String, CodingKey {
        case holdKeyringRead, holdKeyringPut, edits
      }

      init() {}

      init(from decoder: any Decoder) throws {
        server = try ServerStandIn(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        holdKeyringRead = try container.decode(Bool.self, forKey: .holdKeyringRead)
        holdKeyringPut = try container.decode(Bool.self, forKey: .holdKeyringPut)
        edits = try container.decode([String: String].self, forKey: .edits)
      }

      func encode(to encoder: any Encoder) throws {
        try server.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(holdKeyringRead, forKey: .holdKeyringRead)
        try container.encode(holdKeyringPut, forKey: .holdKeyringPut)
        try container.encode(edits, forKey: .edits)
      }
    }

    private var state = State()
    private let fileURL: URL
    private let readHeldMarkerURL: URL
    private let putHeldMarkerURL: URL
    private let servedMarkerURL: URL
    private let masterKey: @Sendable () throws(KeychainReadFailure) -> SymmetricKey?
    private var fileData: Data?
    private var isStopped = false

    init(
      directory: URL, masterKey: @escaping @Sendable () throws(KeychainReadFailure) -> SymmetricKey?
    ) {
      fileURL = directory.appendingPathComponent("fake-server.json")
      readHeldMarkerURL = directory.appendingPathComponent("fake-server-keyring-read-held")
      putHeldMarkerURL = directory.appendingPathComponent("fake-server-keyring-put-held")
      servedMarkerURL = directory.appendingPathComponent("fake-server-changes-served")
      self.masterKey = masterKey
      if let saved = Self.contents(of: fileURL) {
        state = Self.decoded(saved, from: fileURL)
        fileData = saved
      }
    }

    /// Every call of `NotesAPI` from now on is refused as one that cannot reach the server, and writes no file: a test
    /// that removes the folder stops the server first.
    func stop() {
      isStopped = true
    }

    /// How many rows a page of `changes` holds: the server's 500, or a test's few.
    func setChangesPageSize(_ size: Int) {
      changesPageSize = size
    }

    private static func contents(of fileURL: URL) -> Data? {
      guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
      do {
        return try Data(contentsOf: fileURL)
      } catch {
        fatalError("the fake server's state file \(fileURL.path) cannot be read: \(error)")
      }
    }

    private static func decoded(_ data: Data, from fileURL: URL) -> State {
      do {
        return try JSONDecoder().decode(State.self, from: data)
      } catch {
        fatalError(
          "the fake server's state file \(fileURL.path) does not decode: \(error)")
      }
    }

    /// A test's rewrite lands only while the app has no write in flight: the app's own save would replace it.
    ///
    /// Every call of the API begins here, so a stopped server is refused here.
    private func reloadIfRewritten() throws {
      guard !isStopped else { throw NotesAPIError.network }
      guard let data = Self.contents(of: fileURL), data != fileData else { return }
      state = Self.decoded(data, from: fileURL)
      fileData = data
    }

    private func save() throws {
      let data = try JSONEncoder().encode(state)
      try data.write(to: fileURL, options: .atomic)
      fileData = data
    }

    func changes(since: Int) throws -> ChangesResponse {
      try reloadIfRewritten()
      try applyEdits()
      let page = state.server.changes(since: since, pageSize: changesPageSize)
      // A UI test reads the served seq to know a pull carried its row to the app.
      try Data(String(page.next).utf8).write(to: servedMarkerURL, options: .atomic)
      return page
    }

    private func applyEdits() throws {
      guard !state.edits.isEmpty else { return }
      guard let key = try masterKey() else { throw NotesAPIError.badResponse }
      for (id, text) in state.edits.sorted(by: { $0.key < $1.key }) {
        guard state.server.notes[id] != nil else {
          fatalError("the edit scripted for \(id) names no row the server holds")
        }
        state.server.saveElsewhere(
          id: id, blob: try NotesCrypto.encryptNote(text, id: id, key: key),
          now: millisecondsSince1970())
      }
      state.edits = [:]
      try save()
    }

    func putNote(id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent) throws
      -> PutNoteOutcome
    {
      try reloadIfRewritten()
      let outcome = try state.server.putNote(
        id: id, base: base, sameAsBase: sameAsBase, content: content, now: millisecondsSince1970())
      if case .applied = outcome { try save() }
      return outcome
    }

    func keyring() async throws -> KeyringState {
      try reloadIfRewritten()
      try await waitOutHold(\.holdKeyringRead, marker: readHeldMarkerURL)
      return state.server.keyring
    }

    func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
      try reloadIfRewritten()
      try await waitOutHold(\.holdKeyringPut, marker: putHeldMarkerURL)
      let outcome = try state.server.putKeyring(baseVersion: baseVersion, blob: blob)
      if case .applied = outcome { try save() }
      return outcome
    }

    /// Keeps a keyring call waiting while the test's hold stands, its marker telling the test so.
    ///
    /// The actor stays free while it waits: a sync's pull lands through it during a held PUT, the point of that hold.
    private func waitOutHold(_ held: KeyPath<State, Bool>, marker: URL) async throws {
      guard state[keyPath: held] else { return }
      try Data().write(to: marker, options: .atomic)
      while state[keyPath: held] {
        do {
          try await Task.sleep(for: .milliseconds(100))
        } catch {
          throw NotesAPIError.cancelled
        }
        try reloadIfRewritten()
      }
      do {
        try FileManager.default.removeItem(at: marker)
      } catch CocoaError.fileNoSuchFile {
      }
    }

    func replaceKeyring(with blob: Data) throws {
      state.server.setKeyring(blob)
      try save()
    }

    func removeKeyring() throws {
      state.server.setKeyring(nil)
      try save()
    }

    /// Another device's save of the row that stands: its blob, or nil for its delete.
    func saveElsewhere(_ id: String, blob: Data?, updatedAt: Int = millisecondsSince1970()) throws {
      guard state.server.notes[id] != nil else {
        fatalError("no row \(id) stands on the server for another device to save")
      }
      state.server.saveElsewhere(id: id, blob: blob, now: updatedAt)
      try save()
    }

    func row(_ id: String) -> ServerStandIn.Row? {
      state.server.notes[id]
    }
  }
#endif
