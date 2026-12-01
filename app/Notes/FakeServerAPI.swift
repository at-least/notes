import Foundation
import NotesAPI

#if DEBUG
    /// State persists to a JSON file in the test's temp directory, so a
    /// relaunch keeps the server state too.
    actor FakeServerAPI: NotesAPI {
        /// Matches the server's fixed changes page size.
        private let changesLimit = 500

        private struct Row: Codable {
            var version: Int
            var seq: Int
            var deleted: Bool
            var blob: Data?
            var updatedAt: Int
        }

        private struct State: Codable {
            var notes: [String: Row] = [:]
            var keyringVersion = 0
            var keyringBlob: Data?
            var nextSeq = 0
        }

        private var state = State()
        private let fileURL: URL
        /// The file as this actor last read or wrote it; the disk holding
        /// anything else is a test's rewrite.
        private var fileData: Data?

        init(directory: URL) {
            fileURL = directory.appendingPathComponent("fake-server.json")
            let saved = try? Data(contentsOf: fileURL)
            if let saved, let decoded = try? JSONDecoder().decode(State.self, from: saved) {
                state = decoded
            }
            fileData = saved
        }

        /// A UI test rewrites the file while the app runs, to change the
        /// server under a live app (NotesUITests' home-press test).
        ///
        /// The real server has no file, so this is the fake's alone: before
        /// a request is served, a file that no longer matches the last read
        /// or write replaces the state. Bytes are compared, not the
        /// modification date: the bytes are the truth and the date a proxy
        /// for them. A rewrite lands only once the app has no write in
        /// flight — one that did would be replaced by the app's own save.
        private func reloadIfRewritten() {
            guard let data = try? Data(contentsOf: fileURL), data != fileData,
                let decoded = try? JSONDecoder().decode(State.self, from: data)
            else { return }
            state = decoded
            fileData = data
        }

        private func save() throws {
            let data = try JSONEncoder().encode(state)
            try data.write(to: fileURL, options: .atomic)
            fileData = data
        }

        func changes(since: Int) throws -> ChangesResponse {
            reloadIfRewritten()
            let matching = state.notes
                .filter { $0.value.seq > since }
                .sorted { $0.value.seq < $1.value.seq }
            let page = matching.prefix(changesLimit)
            return ChangesResponse(
                epoch: "epoch-ui",
                notes: page.map { noteRow(id: $0.key, row: $0.value) },
                next: page.last?.value.seq ?? since,
                more: page.count == changesLimit
            )
        }

        func putNote(id: String, baseVersion: Int, content: NoteContent) throws -> PutNoteOutcome {
            reloadIfRewritten()
            let existing = state.notes[id]
            if let existing, existing.version != baseVersion {
                return .conflict(current: noteRow(id: id, row: existing))
            }
            if existing == nil, baseVersion != 0 {
                return .conflict(current: nil)
            }
            let blob: Data?
            let deleted: Bool
            switch content {
            case .live(let data):
                blob = data
                deleted = false
            case .deleted:
                blob = nil
                deleted = true
            }
            let version = (existing?.version ?? 0) + 1
            state.nextSeq += 1
            state.notes[id] = Row(
                version: version, seq: state.nextSeq, deleted: deleted, blob: blob, updatedAt: nowMs()
            )
            try save()
            return .applied(version: version)
        }

        func getKeyring() throws -> KeyringState {
            reloadIfRewritten()
            guard let blob = state.keyringBlob else { return .absent }
            return .present(KeyringResponse(version: state.keyringVersion, blob: blob))
        }

        func putKeyring(baseVersion: Int, blob: Data) throws -> PutKeyringOutcome {
            reloadIfRewritten()
            if state.keyringBlob != nil, state.keyringVersion != baseVersion {
                return .conflict(currentVersion: state.keyringVersion)
            }
            if state.keyringBlob == nil, baseVersion != 0 {
                // The server answers 400 for this base: no keyring row exists.
                throw NotesAPIError.badRequest
            }
            state.keyringVersion = baseVersion + 1
            state.keyringBlob = blob
            try save()
            return .applied(version: state.keyringVersion)
        }

        private func noteRow(id: String, row: Row) -> NoteRow {
            NoteRow(
                id: id, version: row.version,
                deleted: row.deleted, blob: row.blob, updatedAt: row.updatedAt
            )
        }
    }
#endif
