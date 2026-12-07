import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

#if DEBUG
    actor FakeServerAPI: NotesAPI {
        /// Matches the server's fixed changes page size.
        private let changesLimit = 500

        struct Row: Codable {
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
            // The three fields below are written by a UI test's rewrite of the file; the real server has none.

            var keyringReadDelayMs = 0
            var holdKeyringPut = false
            /// Sealed under the device's own key: a pulled edit's blob must open here.
            var edits: [String: String] = [:]
        }

        private var state = State()
        private let fileURL: URL
        private let holdMarkerURL: URL
        private let masterKey: @Sendable () throws -> SymmetricKey?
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
            let page = matching.prefix(changesLimit)
            return ChangesResponse(
                epoch: "epoch-ui",
                notes: page.map { noteRow(id: $0.key, row: $0.value) },
                next: page.last?.value.seq ?? since,
                more: page.count == changesLimit
            )
        }

        private func applyEdits() throws {
            guard !state.edits.isEmpty else { return }
            guard let key = try masterKey() else { throw NotesAPIError.badResponse }
            for (id, text) in state.edits {
                guard var row = state.notes[id] else {
                    preconditionFailure("the edit scripted for \(id) names no row the server holds")
                }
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
            // The actor stays free while the PUT waits: a sync's pull lands
            // through it, which is the point of the hold.
            if state.holdKeyringPut {
                try Data().write(to: holdMarkerURL, options: .atomic)
            }
            while state.holdKeyringPut {
                try? await Task.sleep(for: .milliseconds(100))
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

        /// Another device's change of the password record: the next sync finds this device's key stale under it.
        func replaceKeyring(with blob: Data) throws {
            state.keyringVersion += 1
            state.keyringBlob = blob
            try save()
        }

        /// A server that lost its record: the next read of it leads to setup.
        func removeKeyring() throws {
            state.keyringBlob = nil
            try save()
        }

        /// Another device's edit of a row, stamped with the time that device gave it: the next pull brings it.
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
