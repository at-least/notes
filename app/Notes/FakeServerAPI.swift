import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

#if DEBUG
    /// The in-process fake server a UI-test launch and the model's unit
    /// tests run on: its state persists to a JSON file in the test's temp
    /// directory, so a relaunch keeps the server state too.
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
            // The three fields below are UI-test hooks, scripted by a test's
            // rewrite of the file; the real server has none of them.

            /// How long every keyring read waits first, so a test finds a
            /// flow still in flight (a second Lock press while the first
            /// seals).
            var keyringReadDelayMs = 0
            /// The keyring PUT waits, polling the file, until a test's
            /// rewrite clears it (60 s at most).
            ///
            /// That is the window in which a test lands a sync's pull during
            /// a change of password. While it waits, a marker file beside
            /// the state file says so, so the test knows the window is open.
            var holdKeyringPut = false
            /// Notes the next changes read re-serves with this text — another
            /// device's edit — at a new version and seq, sealed under the
            /// device's own key (the only way a test can land a pulled edit:
            /// the blob must open here).
            var edits: [String: String] = [:]
        }

        private var state = State()
        private let fileURL: URL
        private let holdMarkerURL: URL
        private let masterKey: @Sendable () throws -> SymmetricKey?
        /// The file as this actor last read or wrote it; the disk holding
        /// anything else is a test's rewrite.
        private var fileData: Data?

        init(directory: URL, masterKey: @escaping @Sendable () throws -> SymmetricKey?) {
            fileURL = directory.appendingPathComponent("fake-server.json")
            holdMarkerURL = directory.appendingPathComponent("fake-server-keyring-put-held")
            self.masterKey = masterKey
            if let saved = Self.contents(of: fileURL) {
                state = Self.decoded(saved, from: fileURL)
                fileData = saved
            }
        }

        /// The state file's bytes; nil when there is no file yet, which is
        /// a server nothing was sent to.
        ///
        /// A file that is there and cannot be read, or does not decode, is
        /// broken test equipment: it stops the app, naming the file.
        private static func contents(of fileURL: URL) -> Data? {
            // A folder that cannot be made (the store's own failure, which a
            // test stages) holds no file either.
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

        /// Takes a test's rewrite of the file as the state, before a request
        /// is served.
        ///
        /// A UI test rewrites the file while the app runs, to change the
        /// server under a live app (NotesUITests' home-press test). The real
        /// server has no file, so this is the fake's alone: a file that no
        /// longer matches the last read or write replaces the state. Bytes are compared, not the
        /// modification date: the bytes are the truth and the date a proxy
        /// for them. A rewrite lands only once the app has no write in
        /// flight — one that did would be replaced by the app's own save.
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
            let page = matching.prefix(changesLimit)
            return ChangesResponse(
                epoch: "epoch-ui",
                notes: page.map { noteRow(id: $0.key, row: $0.value) },
                next: page.last?.value.seq ?? since,
                more: page.count == changesLimit
            )
        }

        /// Lands the test's edits before the page is cut: each row takes its
        /// new text, sealed like a push would, and moves past the device's
        /// cursor.
        private func applyEdits() throws {
            guard !state.edits.isEmpty else { return }
            guard let key = try masterKey() else { throw NotesAPIError.badResponse }
            for (id, text) in state.edits {
                guard var row = state.notes[id] else { continue }
                row.blob = try NotesCrypto.encryptNote(text, id: id, key: key)
                row.version += 1
                state.nextSeq += 1
                row.seq = state.nextSeq
                row.updatedAt = nowMs()
                state.notes[id] = row
            }
            state.edits = [:]
            try save()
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

        func getKeyring() async throws -> KeyringState {
            reloadIfRewritten()
            if state.keyringReadDelayMs > 0 {
                try? await Task.sleep(for: .milliseconds(state.keyringReadDelayMs))
                reloadIfRewritten()
            }
            guard let blob = state.keyringBlob else { return .absent }
            return .present(KeyringResponse(version: state.keyringVersion, blob: blob))
        }

        func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
            reloadIfRewritten()
            var waitedMs = 0
            // The actor stays free while the PUT waits: a sync's pull lands
            // through it, which is the point of the hold.
            if state.holdKeyringPut {
                try Data().write(to: holdMarkerURL, options: .atomic)
            }
            while state.holdKeyringPut, waitedMs < 60_000 {
                try? await Task.sleep(for: .milliseconds(100))
                waitedMs += 100
                reloadIfRewritten()
            }
            do {
                try FileManager.default.removeItem(at: holdMarkerURL)
            } catch CocoaError.fileNoSuchFile {
                // No hold, no marker.
            }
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
                content: row.blob.map(NoteContent.live) ?? .deleted, updatedAt: row.updatedAt
            )
        }
    }
#endif
