import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync

#if DEBUG
    actor FakeServerAPI: NotesAPI {
        private let changesPageSize = 500

        struct Row: Codable {
            var version: Int
            var seq: Int
            var isDeleted: Bool
            var blob: Data?
            var updatedAt: Int

            enum CodingKeys: String, CodingKey {
                case version, seq, blob, updatedAt
                case isDeleted = "deleted"
            }
        }

        private struct State: Codable {
            var notes: [String: Row] = [:]
            var keyringVersion = 0
            var keyringBlob: Data?
            var nextSeq = 0
            // The three fields below are written by a UI test's rewrite of the file; the real server has none.

            var holdKeyringRead = false
            var holdKeyringPut = false
            var edits: [String: String] = [:]
        }

        private var state = State()
        private let fileURL: URL
        private let readHeldMarkerURL: URL
        private let putHeldMarkerURL: URL
        private let servedMarkerURL: URL
        private let masterKey: @Sendable () throws(KeychainReadFailure) -> SymmetricKey?
        private var fileData: Data?

        init(directory: URL, masterKey: @escaping @Sendable () throws(KeychainReadFailure) -> SymmetricKey?) {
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

        private static func contents(of fileURL: URL) -> Data? {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
            do {
                return try Data(contentsOf: fileURL)
            } catch {
                preconditionFailure("the fake server's state file \(fileURL.path) cannot be read: \(error)")
            }
        }

        private static func decoded(_ data: Data, from fileURL: URL) -> State {
            do {
                return try JSONDecoder().decode(State.self, from: data)
            } catch {
                preconditionFailure("the fake server's state file \(fileURL.path) does not decode: \(error)")
            }
        }

        /// A test's rewrite lands only while the app has no write in flight: the app's own save would replace it.
        private func reloadIfRewritten() {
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
            reloadIfRewritten()
            try applyEdits()
            let matching = state.notes
                .filter { $0.value.seq > since }
                .sorted { $0.value.seq < $1.value.seq }
            let page = matching.prefix(changesPageSize)
            let next = page.last?.value.seq ?? since
            // A UI test reads the served seq to know a pull carried its row to the app.
            try Data(String(next).utf8).write(to: servedMarkerURL, options: .atomic)
            return ChangesResponse(
                epoch: "epoch-ui",
                notes: page.map { noteRow(id: $0.key, row: $0.value) },
                next: next,
                hasMore: page.count == changesPageSize
            )
        }

        private func applyEdits() throws {
            guard !state.edits.isEmpty else { return }
            guard let key = try masterKey() else { throw NotesAPIError.badResponse }
            for (id, text) in state.edits.sorted(by: { $0.key < $1.key }) {
                guard var row = state.notes[id] else {
                    preconditionFailure("the edit scripted for \(id) names no row the server holds")
                }
                row.blob = try NotesCrypto.encryptNote(text, id: id, key: key)
                row.version += 1
                state.nextSeq += 1
                row.seq = state.nextSeq
                row.updatedAt = millisecondsSince1970()
                state.notes[id] = row
            }
            state.edits = [:]
            try save()
        }

        func putNote(id: String, baseVersion: Int, content: NoteContent) throws -> PutNoteOutcome {
            // The server's id pattern (`isLowercaseUUID` in NotesHTTP): another id is its 400 "id must be a lowercase UUID", which the
            // client reads as badRequest.
            guard id.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/) != nil else {
                throw NotesAPIError.badRequest
            }
            reloadIfRewritten()
            let existing = state.notes[id]
            if let existing, existing.version != baseVersion {
                return .conflict(current: noteRow(id: id, row: existing))
            }
            if existing == nil, baseVersion != 0 {
                return .conflict(current: nil)
            }
            let blob: Data?
            let isDeleted: Bool
            switch content {
            case .live(let data):
                blob = data
                isDeleted = false
            case .deleted:
                blob = nil
                isDeleted = true
            }
            let version = (existing?.version ?? 0) + 1
            state.nextSeq += 1
            state.notes[id] = Row(
                version: version, seq: state.nextSeq, isDeleted: isDeleted, blob: blob,
                updatedAt: millisecondsSince1970()
            )
            try save()
            return .applied(version: version)
        }

        func keyring() async throws -> KeyringState {
            reloadIfRewritten()
            try await waitOutHold(\.holdKeyringRead, marker: readHeldMarkerURL)
            guard let blob = state.keyringBlob else { return .absent }
            return .present(KeyringResponse(version: state.keyringVersion, blob: blob))
        }

        func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
            reloadIfRewritten()
            try await waitOutHold(\.holdKeyringPut, marker: putHeldMarkerURL)
            if state.keyringBlob != nil, state.keyringVersion != baseVersion {
                return .conflict
            }
            if state.keyringBlob == nil, baseVersion != 0 {
                throw NotesAPIError.badRequest
            }
            state.keyringVersion = baseVersion + 1
            state.keyringBlob = blob
            try save()
            return .applied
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
                reloadIfRewritten()
            }
            do {
                try FileManager.default.removeItem(at: marker)
            } catch CocoaError.fileNoSuchFile {
            }
        }

        func replaceKeyring(with blob: Data) throws {
            state.keyringVersion += 1
            state.keyringBlob = blob
            try save()
        }

        func removeKeyring() throws {
            state.keyringBlob = nil
            try save()
        }

        func replaceRow(_ id: String, with blob: Data, updatedAt: Int) throws {
            guard var row = state.notes[id] else {
                preconditionFailure("no row \(id) stands on the server to replace")
            }
            row.blob = blob
            row.version += 1
            state.nextSeq += 1
            row.seq = state.nextSeq
            row.updatedAt = updatedAt
            state.notes[id] = row
            try save()
        }

        func row(_ id: String) -> Row? {
            state.notes[id]
        }

        private func noteRow(id: String, row: Row) -> NoteRow {
            NoteRow(
                id: id, version: row.version,
                content: row.blob.map(NoteContent.live) ?? .deleted, updatedAt: row.updatedAt
            )
        }
    }
#endif
