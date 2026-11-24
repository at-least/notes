import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto

public enum SyncStatus: Equatable, Sendable {
    case idle
    case syncing
    case synced
    /// N dirty notes are waiting.
    case waiting(Int)
    /// The last request failed on the network.
    case offline
    /// The server's key_id differs from the Keychain key.
    case needsUnlock
    /// A note could not sync or could not be decrypted.
    case failed(String)
}

/// Push, then pull, one sync at a time (PLAN.md, Client store and sync).
public actor Sync {
    /// Returns the master key from the Keychain, or nil before first unlock.
    /// Sync reads it on every run so a changed key_id stops the run.
    public typealias MasterKeyProvider = @Sendable () async throws -> SymmetricKey?

    public init(store: LocalStore, api: NotesAPI, masterKey: MasterKeyProvider) {
        fatalError("unimplemented (stage 4)")
    }

    public func status() async -> SyncStatus {
        fatalError("unimplemented (stage 4)")
    }

    /// Runs push, then pull, and updates the status. Safe to call from any
    /// trigger; concurrent calls collapse into the running one.
    @discardableResult
    public func syncNow() async -> SyncStatus {
        fatalError("unimplemented (stage 4)")
    }
}
