import AppKit
import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesSync
import SwiftUI
import Synchronization
import Testing

@testable import Notes

/// One item in memory, which stands in for the login keychain: the system's calls are in no target of this package
/// (app/Package.swift).
private final class KeychainItem: Sendable {
  private let data = Mutex<Data?>(nil)

  var calls: SecItemCalls {
    SecItemCalls(
      add: { [self] in set($0) },
      update: { [self] _, held in
        data.withLock { $0 } == nil ? errSecItemNotFound : set(held)
      },
      copy: { [self] _, result in
        guard let held = data.withLock({ $0 }) else { return errSecItemNotFound }
        result = held as AnyObject
        return errSecSuccess
      })
  }

  func remove() { data.withLock { $0 = nil } }

  private func set(_ item: [String: Any]) -> OSStatus {
    guard let key = item[kSecValueData as String] as? Data else { return errSecParam }
    data.withLock { $0 = key }
    return errSecSuccess
  }
}

/// The fake server behind two gates: a test closes one to hold a Lock press or a password change at its read of the record,
/// or the other to hold a change that the server may have taken by then.
private struct HeldAtTheRecord: NotesAPI {
  let api: FakeServerAPI
  let reads: DerivationGate
  let puts: DerivationGate

  func changes(since: Int) async throws -> ChangesResponse { try await api.changes(since: since) }

  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    try await api.putNote(
      id: id, base: base, sameAsBase: sameAsBase, content: content, epoch: epoch)
  }

  func keyring() async throws -> KeyringRead {
    await reads.pass()
    return try await api.keyring()
  }

  func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws -> PutKeyringOutcome {
    await puts.pass()
    return try await api.putKeyring(baseVersion: baseVersion, blob: blob, epoch: epoch)
  }
}

/// The app's model as the Mac's app has it, on a store in the test's temporary folder, with the fake server and with a
/// Keychain item in memory.
@MainActor
struct NotesOnAMac {
  static let password: Password = "pw"

  let model: AppModel
  let api: FakeServerAPI
  let store: LocalStore
  let time = TestTime()
  let derivations = DerivationGate()
  /// Stand before each read of the record and before each put of it.
  let recordReads = DerivationGate()
  let recordPuts = DerivationGate()
  private let keychain: MasterKeychain
  private let item = KeychainItem()

  /// Once its password is set up and the notes screen stands; not started, its model still launches.
  init(isStarted: Bool = true) async throws {
    let folder = try TemporaryFolder.ofThisTest()
    let keychain = MasterKeychain(service: "in memory", calls: item.calls)
    let api = FakeServerAPI(
      directory: folder.url,
      masterKey: { () async throws(KeychainReadFailure) -> SymmetricKey? in
        try await keychain.masterKey()
      })
    folder.atTheTestsEnd { await api.stop() }
    let derivations = derivations
    folder.atTheTestsEnd { await derivations.open() }
    let recordPuts = recordPuts
    folder.atTheTestsEnd { await recordPuts.open() }
    let recordReads = recordReads
    folder.atTheTestsEnd { await recordReads.open() }
    (self.api, self.keychain) = (api, keychain)
    store = try await openStore(at: folder.url.appendingPathComponent("notes.sqlite"))
    var waits = Waits.standard
    // The model sleeps it by the system's clock, and no window of a test is painted
    waits.launchFloor = .zero
    model = AppModel(
      api: HeldAtTheRecord(api: api, reads: recordReads, puts: recordPuts), store: store,
      keychain: keychain,
      idiom: .mac, waits: waits, runAfter: time.runAfter,
      timeGoneBy: { [time] in time.now }, beforeDerivation: { await derivations.pass() })
    guard isStarted else { return }
    await model.start()
    await model.beginSetup(password: Self.password)
    guard case .notes = model.route else { throw DidNot("the setup ended on \(model.route)") }
  }

  /// A new note, selected, with `text` in it, that the server has too.
  func note(_ text: String) async throws -> String {
    await model.openNewNote()
    let id = try #require(model.selectedNoteID, "New Note selected nothing")
    if !text.isEmpty { model.editTyped(id: id, in: model.editedNote, from: "", to: text) }
    await model.settled()
    await model.syncNow()
    await model.settled()
    return id
  }

  /// Another device's text in the note `id`, brought by a sync.
  func sync(_ text: String, into id: String) async throws {
    let key = try #require(try await keychain.masterKey())
    try await api.saveElsewhere(
      id, blob: NotesCrypto.encryptNote(text, id: id, key: key),
      updatedAt: millisecondsSince1970())
    await model.syncNow()
    await model.settled()
    try #require(
      try await store.note(id: id)?.text == text, "the sync did not bring the other device's text")
  }

  /// Takes the key out of the Keychain item, as a reset of it does: the next sync ends the session.
  func forgetTheKey() { item.remove() }

  func text(of id: String) async throws -> String? { try await store.note(id: id)?.text }

  /// The text in the locked note `id`, as the store has it.
  func lockedText(of id: String, under password: Password = password) async throws -> String {
    let blob = try #require(try await store.note(id: id)?.blob, "the note is not locked")
    return try NotesCrypto.unlockLockedNote(blob, password: password).text
  }

  /// Presses Lock on the open note, and returns once it is locked.
  func lock() async throws {
    model.pressLock()
    try await locked()
  }

  /// Returns once the note that Lock was pressed on is locked.
  func locked() async throws {
    try await waitUntil("the lock") {
      model.selectedNote?.isLocked == true && model.lockPress == nil
    }
    await model.settled()
  }

  /// The app's own notes screen, in a window that is never shown.
  func screen() throws -> NotesScreen {
    let window = windowNeverShown()
    window.contentView = NSHostingView(rootView: ContentView(model: model))
    try TemporaryFolder.ofThisTest().atTheTestsEnd {
      await MainActor.run {
        if window.isVisible { Issue.record("the test showed its window on the screen") }
        window.contentView = nil
      }
    }
    return NotesScreen(window: window)
  }
}

@MainActor
struct NotesScreen {
  let window: NSWindow

  /// The open note's editor once it shows `text`. A window that is not shown is laid out by nobody else.
  func editor(showing text: String) async throws -> FocusTextView {
    var editor: FocusTextView?
    try await waitUntil("the editor with the text \"\(text)\"") {
      layOut()
      editor = window.contentView.flatMap(Self.editor(in:))
      return editor?.string == text
    }
    return try #require(editor)
  }

  func layOut() { window.contentView?.layoutSubtreeIfNeeded() }

  /// Returns once the screen gave `editor` the note's text `text`, which it shows only where no input method composes.
  func gives(_ text: String, to editor: FocusTextView) async throws {
    let coordinator = try #require(editor.delegate as? MarkdownEditor.Coordinator)
    try await waitUntil("the text \"\(text)\" given to the editor") {
      layOut()
      return coordinator.parent.text == text
    }
  }

  private static func editor(in view: NSView) -> FocusTextView? {
    if let editor = view as? FocusTextView { return editor }
    return view.subviews.lazy.compactMap(editor(in:)).first
  }
}
