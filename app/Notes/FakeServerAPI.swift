import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesLog
import NotesSync

#if DEBUG
  /// The server in the app's own process, for the UI tests and the app's unit tests: `ServerStandIn` answers, and this
  /// keeps it in a file that a test reads and rewrites.
  actor FakeServerAPI: NotesAPI {
    private var changesPageSize = ServerStandIn.pageSize

    /// The file: the server's fields, and beside them what a UI test's rewrite asks for, which the real server has not.
    struct State: Codable, NotShown {
      var server = ServerStandIn()
      var holdKeyringRead = false
      var holdKeyringPut = false
      /// While it stands a page of `changes` holds one row, and the read behind the first page waits: the app has written
      /// that page's row, and its sync has not ended.
      var holdSecondPage = false
      var edits: [String: String] = [:]
      /// The bytes of a locked note that another device locked, by the note's id: the save of them comes with the next
      /// pull, sealed under this app's master key, as a file that a test writes cannot hold it.
      var locks: [String: Lock] = [:]

      struct Lock: Codable, NotShown {
        let bytes: Data
        let updatedAt: Int
      }

      enum CodingKeys: String, CodingKey {
        case holdKeyringRead, holdKeyringPut, holdSecondPage, edits, locks
      }

      init() {}

      init(from decoder: any Decoder) throws {
        server = try ServerStandIn(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        holdKeyringRead = try container.decode(Bool.self, forKey: .holdKeyringRead)
        holdKeyringPut = try container.decode(Bool.self, forKey: .holdKeyringPut)
        holdSecondPage = try container.decode(Bool.self, forKey: .holdSecondPage)
        edits = try container.decode([String: String].self, forKey: .edits)
        locks = try container.decode([String: Lock].self, forKey: .locks)
      }

      func encode(to encoder: any Encoder) throws {
        try server.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(holdKeyringRead, forKey: .holdKeyringRead)
        try container.encode(holdKeyringPut, forKey: .holdKeyringPut)
        try container.encode(holdSecondPage, forKey: .holdSecondPage)
        try container.encode(edits, forKey: .edits)
        try container.encode(locks, forKey: .locks)
      }
    }

    private var state = State()
    private let fileURL: URL
    private let readHeldMarkerURL: URL
    private let putHeldMarkerURL: URL
    private let secondPageHeldMarkerURL: URL
    private let servedMarkerURL: URL
    private let masterKey: @Sendable () async throws(KeychainReadFailure) -> SymmetricKey?
    private var fileData: Data?
    private var isStopped = false
    private var hasServedAFirstPage = false

    init(
      directory: URL,
      masterKey: @escaping @Sendable () async throws(KeychainReadFailure) -> SymmetricKey?
    ) {
      fileURL = directory.appendingPathComponent("fake-server.json")
      readHeldMarkerURL = directory.appendingPathComponent("fake-server-keyring-read-held")
      putHeldMarkerURL = directory.appendingPathComponent("fake-server-keyring-put-held")
      secondPageHeldMarkerURL = directory.appendingPathComponent("fake-server-second-page-held")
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
        stopTheProgram("the fake server's state file \(path: fileURL) cannot be read: \(error)")
      }
    }

    private static func decoded(_ data: Data, from fileURL: URL) -> State {
      do {
        return try JSONDecoder().decode(State.self, from: data)
      } catch {
        stopTheProgram(
          "the fake server's state file \(path: fileURL) does not decode: \(error)")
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

    func changes(since: Int) async throws -> ChangesResponse {
      try reloadIfRewritten()
      try await applyScriptedSaves()
      if hasServedAFirstPage {
        try await waitOutHold(\.holdSecondPage, marker: secondPageHeldMarkerURL)
      }
      hasServedAFirstPage = state.holdSecondPage
      let page = state.server.changes(
        since: since, pageSize: state.holdSecondPage ? 1 : changesPageSize)
      // A UI test reads the served seq to know a pull carried its row to the app.
      try Data(String(page.next).utf8).write(to: servedMarkerURL, options: .atomic)
      return page
    }

    private func applyScriptedSaves() async throws {
      guard !state.edits.isEmpty || !state.locks.isEmpty else { return }
      guard let key = try await masterKey() else { throw NotesAPIError.badResponse }
      for (id, text) in state.edits.sorted(by: { $0.key < $1.key }) {
        guard state.server.notes[id] != nil else {
          stopTheProgram("the edit scripted for \(id: id) names no row the server holds")
        }
        state.server.saveElsewhere(
          id: id, blob: try NotesCrypto.encryptNote(text, id: id, key: key),
          now: millisecondsSince1970())
      }
      state.edits = [:]
      for (id, lock) in state.locks.sorted(by: { $0.key < $1.key }) {
        state.server.saveElsewhere(
          id: id,
          blob: try NotesCrypto.encryptLockedNote(LockedNote(bytes: lock.bytes), id: id, key: key),
          now: lock.updatedAt)
      }
      state.locks = [:]
      try save()
    }

    func putNote(
      id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
    ) throws -> PutNoteOutcome {
      try reloadIfRewritten()
      let outcome = try state.server.putNote(
        id: id, base: base, sameAsBase: sameAsBase, content: content, epoch: epoch,
        now: millisecondsSince1970())
      if case .applied = outcome { try save() }
      return outcome
    }

    func keyring() async throws -> KeyringRead {
      try reloadIfRewritten()
      try await waitOutHold(\.holdKeyringRead, marker: readHeldMarkerURL)
      return state.server.keyringRead
    }

    func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
      -> PutKeyringOutcome
    {
      try reloadIfRewritten()
      try await waitOutHold(\.holdKeyringPut, marker: putHeldMarkerURL)
      let outcome = try state.server.putKeyring(
        baseVersion: baseVersion, blob: blob, epoch: epoch)
      if case .applied = outcome { try save() }
      return outcome
    }

    /// Keeps a call waiting while the test's hold stands, its marker telling the test so.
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

    func copy() -> ServerStandIn.Copy {
      state.server.copy()
    }

    func restore(_ copy: ServerStandIn.Copy) throws {
      state.server.restore(copy)
      try save()
    }

    func startAgain() throws {
      state.server.startAgain()
      try save()
    }

    func empty() throws {
      state.server.empty()
      try save()
    }

    func removeKeyring() throws {
      state.server.setKeyring(nil)
      try save()
    }

    /// Another device's save of the row that stands: its blob, or nil for its delete.
    func saveElsewhere(_ id: String, blob: Data?, updatedAt: Int = millisecondsSince1970()) throws {
      guard state.server.notes[id] != nil else {
        stopTheProgram("no row \(id: id) stands on the server for another device to save")
      }
      state.server.saveElsewhere(id: id, blob: blob, now: updatedAt)
      try save()
    }

    /// Another device's lock of the row that stands, or its change of one that is locked, by a device of this app's
    /// master key.
    func saveElsewhere(
      _ id: String, lock: LockedNote, updatedAt: Int = millisecondsSince1970()
    ) async throws {
      guard let key = try await masterKey() else { throw NotesAPIError.badResponse }
      try saveElsewhere(
        id, blob: try NotesCrypto.encryptLockedNote(lock, id: id, key: key), updatedAt: updatedAt)
    }

    func row(_ id: String) -> ServerStandIn.Row? {
      state.server.notes[id]
    }
  }
#endif
