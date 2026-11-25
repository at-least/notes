import Foundation
import NotesAPI

/// The server contract of PLAN.md applied in memory: compare-and-set on
/// version, seq-ordered changes, keyring 404 before first setup. The failure
/// switches stage network errors and lost responses for the sync tests.
actor FakeNotesAPI: NotesAPI {
    struct Row: Sendable {
        var version: Int
        var seq: Int
        var deleted: Bool
        var blob: Data?
        var updatedAt: Int
    }

    private(set) var notes: [String: Row] = [:]
    private(set) var keyringVersion = 0
    private(set) var keyringBlob: Data?
    var epoch: String
    private(set) var clock: Int
    /// Clamp the changes page smaller than 500 to exercise paging.
    var maxPageSize = 500
    /// Every request throws .network until switched back.
    var networkDown = false
    /// putNote applies an accepted write, then drops the response: the client
    /// retries and must detect the lost 200 instead of a conflict copy.
    var loseResponseAfterApply = false
    /// Runs inside putNote before the compare-and-set: edits the local store
    /// the way a user typing during the upload would.
    var editDuringPut: (@Sendable (String) -> Void)?
    /// Runs inside changes before the response: an edit landing while the
    /// pull is in flight.
    var editDuringChanges: (@Sendable () -> Void)?
    /// changes throws .network until switched back; push 200 and pull failure
    /// in the same sync.
    var changesDown = false
    /// putNote throws this error for the id before the compare-and-set: the
    /// server rejecting one note (413, 400) while others are accepted.
    var putErrors: [String: NotesAPIError] = [:]

    private var nextSeq = 0
    private(set) var putNoteIDs: [String] = []
    private(set) var changesSinces: [Int] = []

    init(epoch: String = "epoch-1") {
        self.epoch = epoch
        self.clock = 1_700_000_000_000
    }

    func changes(since: Int, limit: Int) async throws -> ChangesResponse {
        if networkDown { throw NotesAPIError.network }
        if changesDown { throw NotesAPIError.network }
        changesSinces.append(since)
        editDuringChanges?()
        let pageSize = min(max(limit, 1), maxPageSize)
        let matching = notes
            .filter { $0.value.seq > since }
            .sorted { $0.value.seq < $1.value.seq }
        let page = matching.prefix(pageSize)
        return ChangesResponse(
            epoch: epoch,
            notes: page.map { rowValues($0.key, $0.value) },
            next: page.last?.value.seq ?? since,
            more: page.count == pageSize
        )
    }

    func putNote(id: String, baseVersion: Int, deleted: Bool, blob: Data?) async throws -> PutNoteResponse {
        if networkDown { throw NotesAPIError.network }
        putNoteIDs.append(id)
        if let forced = putErrors[id] { throw forced }
        if (blob == nil) != deleted { throw NotesAPIError.badRequest }
        editDuringPut?(id)
        let existing = notes[id]
        if let existing, existing.version != baseVersion {
            throw NotesAPIError.conflict(note: rowValues(id, existing))
        }
        if existing == nil, baseVersion != 0 {
            throw NotesAPIError.conflict(note: nil)
        }
        let version = (existing?.version ?? 0) + 1
        nextSeq += 1
        notes[id] = Row(version: version, seq: nextSeq, deleted: deleted, blob: blob, updatedAt: tick())
        if loseResponseAfterApply {
            throw NotesAPIError.network
        }
        return PutNoteResponse(version: version, seq: nextSeq)
    }

    func getKeyring() async throws -> KeyringResponse? {
        if networkDown { throw NotesAPIError.network }
        guard let blob = keyringBlob else { return nil }
        return KeyringResponse(version: keyringVersion, blob: blob)
    }

    func putKeyring(baseVersion: Int, blob: Data) async throws -> Int {
        if networkDown { throw NotesAPIError.network }
        if keyringBlob != nil, keyringVersion != baseVersion {
            throw NotesAPIError.conflictKeyring(version: keyringVersion, blob: keyringBlob!)
        }
        if keyringBlob == nil, baseVersion != 0 {
            throw NotesAPIError.conflictKeyring(version: 0, blob: Data())
        }
        keyringVersion = baseVersion + 1
        keyringBlob = blob
        return keyringVersion
    }

    // MARK: staging for tests

    func setKeyring(_ data: Data) {
        keyringBlob = data
        keyringVersion = 1
    }

    func row(id: String) -> Row? {
        notes[id]
    }

    /// Overwrite one row the way another device's write would, with a fresh
    /// seq so a pull returns it.
    func overwriteRow(id: String, version: Int, deleted: Bool, blob: Data?) {
        nextSeq += 1
        notes[id] = Row(version: version, seq: nextSeq, deleted: deleted, blob: blob, updatedAt: tick())
    }

    /// A restored server: new epoch, the rows rolled back, everything else
    /// gone.
    func replaceEpoch(_ newEpoch: String, rows: [(id: String, version: Int, deleted: Bool, blob: Data?)]) {
        epoch = newEpoch
        notes = [:]
        nextSeq = 0
        for row in rows {
            overwriteRow(id: row.id, version: row.version, deleted: row.deleted, blob: row.blob)
        }
    }

    func putCalls() -> [String] {
        putNoteIDs
    }

    func changeCalls() -> [Int] {
        changesSinces
    }

    private func tick() -> Int {
        clock += 1
        return clock
    }

    private func rowValues(_ id: String, _ row: Row) -> NoteRow {
        NoteRow(
            id: id, version: row.version, seq: row.seq,
            deleted: row.deleted, blob: row.blob, updatedAt: row.updatedAt
        )
    }
}
