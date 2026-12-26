public import CryptoKit
import Foundation
public import NotesCrypto
public import NotesSync
import Testing

/// One of the person's devices: its store and its sync, driven and read by the texts of its notes alone, so that a test
/// written with it says nothing of versions or blobs.
public struct Device: Sendable {
  public let store: LocalStore
  public let sync: Sync

  public init(fake: FakeNotesAPI, key: SymmetricKey) async throws {
    (store, sync) = try await makeClient(fake: fake, key: key)
  }

  public init(store: LocalStore, sync: Sync) {
    self.store = store
    self.sync = sync
  }

  public func write(_ text: String, at now: Int) async throws -> String {
    let id = testID()
    try await store.createNote(id: id, text: text, now: now)
    return id
  }

  public func edit(_ id: String, to text: String, at now: Int) async throws {
    try await editNote(store, id, to: text, now: now)
  }

  @discardableResult
  public func delete(_ id: String, at now: Int) async throws -> DeletedNote {
    guard let deleted = try await deleteNote(store, id, now: now) else {
      throw FixtureWriteRefused(description: "the fixture's delete of \(id) found no living note")
    }
    return deleted
  }

  public func undo(_ deleted: DeletedNote) async throws {
    try await store.restore(deleted, timeZone: .gmt)
  }

  public func writeLocked(_ text: String, under password: Password, at now: Int) async throws
    -> String
  {
    let id = try await write(text, at: now)
    try await lock(id, under: password, at: now)
    return id
  }

  public func lock(_ id: String, under password: Password, at now: Int) async throws {
    let sealed = try await store.sealPlainNote(id: id, now: now) { text in
      try makeLockedNote(text, password: password).blob
    }
    guard sealed.isSealed else {
      throw FixtureWriteRefused(description: "the fixture's seal of \(id) did not land")
    }
  }

  /// Seals every locked note that opens under `old` again under `new`, from the text this device holds, as a password
  /// change does.
  public func changePassword(from old: Password, to new: Password) async throws {
    for note in try await store.notes() {
      guard let held = note.blob else { continue }
      let blob = try reseal(held, from: old, to: new)
      guard
        try await store.rewrapLockedBlobs([BlobChange(id: note.id, expected: held, blob: blob)])
          .count == 1
      else {
        throw FixtureWriteRefused(description: "the fixture's re-wrap of \(note.id) did not land")
      }
    }
  }

  public func editLocked(_ id: String, to text: String, under password: Password, at now: Int)
    async throws
  {
    guard let held = try await store.note(id: id)?.blob else {
      throw FixtureWriteRefused(description: "the fixture's locked note \(id) is not locked here")
    }
    let key = try NotesCrypto.unlockLockedNote(held, password: password).key
    try await editLockedNote(
      store, id, to: text, openedAs: OpenLock(blob: held, key: key), now: now)
  }

  /// Throws where the sync ends on a problem.
  public func syncToIdle() async throws {
    let end = await sync.syncNow()
    guard end == .idle else {
      throw DidNot("the sync ended as \(String(describingForTest: end)) and not as idle")
    }
  }

  /// The text of each living note, sorted: a conflict copy's as `copy: ` and the text it holds, without the line that
  /// names and dates it, and a locked note's as `locked: `, or `locked copy: ` where it is a conflict copy, and what it
  /// opens to under `password`.
  public func texts(lockedUnder password: Password? = nil) async throws -> [String] {
    try await store.notes().map { note in
      if let text = note.text {
        guard text.hasPrefix("Conflicted copy of "), let end = text.range(of: "\n\n") else {
          return text
        }
        return "copy: " + text[end.upperBound...]
      }
      guard let blob = note.blob, let password else {
        throw FixtureWriteRefused(description: "\(note.id) is locked, and no password was given")
      }
      return (blob.isConflictCopy ? "locked copy: " : "locked: ")
        + (try NotesCrypto.unlockLockedNote(blob, password: password).text)
    }
    .sorted()
  }
}
