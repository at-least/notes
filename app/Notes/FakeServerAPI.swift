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

        init(directory: URL) {
            fileURL = directory.appendingPathComponent("fake-server.json")
            let saved = try? Data(contentsOf: fileURL)
            if let saved, let decoded = try? JSONDecoder().decode(State.self, from: saved) {
                state = decoded
            }
        }

        private func save() throws {
            let data = try JSONEncoder().encode(state)
            try data.write(to: fileURL, options: .atomic)
        }

        func changes(since: Int) throws -> ChangesResponse {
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
            guard let blob = state.keyringBlob else { return .absent }
            return .present(KeyringResponse(version: state.keyringVersion, blob: blob))
        }

        func putKeyring(baseVersion: Int, blob: Data) throws -> PutKeyringOutcome {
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
