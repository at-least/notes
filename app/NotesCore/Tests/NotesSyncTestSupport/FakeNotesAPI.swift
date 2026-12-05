import Foundation
import NotesAPI

/// The server faked in process: both test packages drive it the way the
/// wire would — rows carry versions and a fresh seq per change, puts run a
/// compare-and-set, and the hooks let a test hold or race a sync mid-run.
public actor FakeNotesAPI: NotesAPI {
    public struct Row: Sendable {
        public var version: Int
        var seq: Int
        public var deleted: Bool
        public var blob: Data?
        public var updatedAt: Int
    }

    private(set) var notes: [String: Row] = [:]
    private var keyringVersion = 0
    private var keyringBlob: Data?
    var epoch: String
    private var clock: Int
    /// Page size for `changes`.
    ///
    /// There is no limit parameter on the wire;
    /// the paging tests lower this to exercise more than one page.
    var maxPageSize = 500
    var networkDown = false
    var losesResponseAfterApply = false
    /// Runs before the compare-and-set: edits the store the way a user
    /// typing during the upload would.
    var editDuringPut: (@Sendable (String) -> Void)?
    /// Awaited inside `changes` before the response; a test holds one sync
    /// mid-run here to prove the next trigger waits for it and runs once
    /// more.
    var changesWait: (@Sendable () async -> Void)?
    /// Thrown for the id before the compare-and-set: one note rejected
    /// (413, 400) while others are accepted.
    var putErrors: [String: NotesAPIError] = [:]

    private var nextSeq = 0
    private var putNoteIDs: [String] = []
    private var changesSinces: [Int] = []

    public init(epoch: String = "epoch-1") {
        self.epoch = epoch
        self.clock = 1_700_000_000_000
    }

    public func changes(since: Int) async throws -> ChangesResponse {
        if networkDown { throw NotesAPIError.network }
        changesSinces.append(since)
        await changesWait?()
        let matching =
            notes
            .filter { $0.value.seq > since }
            .sorted { $0.value.seq < $1.value.seq }
        let page = matching.prefix(maxPageSize)
        return ChangesResponse(
            epoch: epoch,
            notes: page.map { noteRow($0.key, $0.value) },
            next: page.last?.value.seq ?? since,
            more: page.count == maxPageSize
        )
    }

    public func putNote(id: String, baseVersion: Int, content: NoteContent) async throws -> PutNoteOutcome {
        if networkDown { throw NotesAPIError.network }
        putNoteIDs.append(id)
        if let forced = putErrors[id] { throw forced }
        editDuringPut?(id)
        let existing = notes[id]
        if let existing, existing.version != baseVersion {
            return .conflict(current: noteRow(id, existing))
        }
        if existing == nil, baseVersion != 0 {
            return .conflict(current: nil)
        }
        let blob: Data?
        let deleted: Bool
        switch content {
        case .live(let uploaded):
            blob = uploaded
            deleted = false
        case .deleted:
            blob = nil
            deleted = true
        }
        let version = (existing?.version ?? 0) + 1
        nextSeq += 1
        notes[id] = Row(version: version, seq: nextSeq, deleted: deleted, blob: blob, updatedAt: tick())
        if losesResponseAfterApply {
            throw NotesAPIError.network
        }
        return .applied(version: version)
    }

    public func getKeyring() async throws -> KeyringState {
        if networkDown { throw NotesAPIError.network }
        guard let blob = keyringBlob else { return .absent }
        return .present(KeyringResponse(version: keyringVersion, blob: blob))
    }

    public func putKeyring(baseVersion: Int, blob: Data) async throws -> PutKeyringOutcome {
        if networkDown { throw NotesAPIError.network }
        if keyringBlob != nil, keyringVersion != baseVersion {
            return .conflict(currentVersion: keyringVersion)
        }
        if keyringBlob == nil, baseVersion != 0 {
            // The server answers 400 for this base: no keyring row exists.
            throw NotesAPIError.badRequest
        }
        keyringVersion = baseVersion + 1
        keyringBlob = blob
        return .applied(version: keyringVersion)
    }

    public func setKeyring(_ blob: Data) {
        keyringBlob = blob
        keyringVersion = 1
    }

    public func row(id: String) -> Row? {
        notes[id]
    }

    /// Overwrite one row the way another device's write would, with a fresh
    /// seq so a pull returns it.
    public func overwriteRow(id: String, version: Int, deleted: Bool, blob: Data?) {
        nextSeq += 1
        notes[id] = Row(version: version, seq: nextSeq, deleted: deleted, blob: blob, updatedAt: tick())
    }

    /// A restored server: a new epoch, the rows rolled back to `rows` with
    /// seqs numbered afresh from 1.
    ///
    /// The keyring and the recorded calls stay, so a test's call counts run
    /// on across the restore.
    public func replaceEpoch(_ newEpoch: String, rows: [(id: String, version: Int, deleted: Bool, blob: Data?)]) {
        epoch = newEpoch
        notes = [:]
        nextSeq = 0
        for row in rows {
            overwriteRow(id: row.id, version: row.version, deleted: row.deleted, blob: row.blob)
        }
    }

    public func putCalls() -> [String] {
        putNoteIDs
    }

    public func changeCalls() -> [Int] {
        changesSinces
    }

    private func tick() -> Int {
        clock += 1
        return clock
    }

    private func noteRow(_ id: String, _ row: Row) -> NoteRow {
        NoteRow(
            id: id, version: row.version,
            content: row.blob.map(NoteContent.live) ?? .deleted, updatedAt: row.updatedAt
        )
    }
}

/// Holds every waiter until release: a test parks one sync inside
/// `changes` with it and proves a second caller waits for the first.
public actor ChangesGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    public func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}
