import Foundation
import NotesAPI

#if DEBUG
    /// The server contract applied in process for UI tests. State persists to a
    /// JSON file in the test's temp directory, so a relaunch keeps the server
    /// state too.
    actor FakeServerAPI: NotesAPI {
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
            let data = try? Data(contentsOf: fileURL)
            if let data, let decoded = try? JSONDecoder().decode(State.self, from: data) {
                state = decoded
            }
        }

        /// A failed write ends the test loudly: surface it instead of hiding.
        private func save() throws {
            let data = try JSONEncoder().encode(state)
            try data.write(to: fileURL, options: .atomic)
        }

        func changes(since: Int, limit: Int) throws -> ChangesResponse {
            let pageLimit = min(max(limit, 1), 500)
            let matching = state.notes
                .filter { $0.value.seq > since }
                .sorted { $0.value.seq < $1.value.seq }
            let page = matching.prefix(pageLimit)
            return ChangesResponse(
                epoch: "epoch-ui",
                notes: page.map { rowValues($0.key, $0.value) },
                next: page.last?.value.seq ?? since,
                more: page.count == pageLimit
            )
        }

        func putNote(id: String, baseVersion: Int, deleted: Bool, blob: Data?) throws -> PutNoteResponse {
            if (blob == nil) != deleted {
                throw NotesAPIError.badRequest
            }
            let existing = state.notes[id]
            if let existing, existing.version != baseVersion {
                throw NotesAPIError.conflict(note: rowValues(id, existing))
            }
            if existing == nil, baseVersion != 0 {
                throw NotesAPIError.conflict(note: nil)
            }
            let version = (existing?.version ?? 0) + 1
            state.nextSeq += 1
            state.notes[id] = Row(
                version: version, seq: state.nextSeq, deleted: deleted, blob: blob, updatedAt: nowMs()
            )
            try save()
            return PutNoteResponse(version: version, seq: state.nextSeq)
        }

        func getKeyring() throws -> KeyringResponse? {
            guard let blob = state.keyringBlob else { return nil }
            return KeyringResponse(version: state.keyringVersion, blob: blob)
        }

        func putKeyring(baseVersion: Int, blob: Data) throws -> Int {
            if state.keyringBlob != nil, state.keyringVersion != baseVersion {
                throw NotesAPIError.conflictKeyring(version: state.keyringVersion, blob: state.keyringBlob!)
            }
            if state.keyringBlob == nil, baseVersion != 0 {
                throw NotesAPIError.conflictKeyring(version: 0, blob: Data())
            }
            state.keyringVersion = baseVersion + 1
            state.keyringBlob = blob
            try save()
            return state.keyringVersion
        }

        private func rowValues(_ id: String, _ row: Row) -> NoteRow {
            NoteRow(
                id: id, version: row.version, seq: row.seq,
                deleted: row.deleted, blob: row.blob, updatedAt: row.updatedAt
            )
        }
    }
#endif
