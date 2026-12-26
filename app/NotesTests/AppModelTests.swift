import CryptoKit
import Foundation
import NotesAPI
import NotesCrypto
import NotesLog
import NotesSync
import OneSQLite
import Security
import SwiftUI
import Synchronization
import Testing
import UIKit
import os

@testable import Notes_iOS

/// `number` in hex, with zeros in front to `width` digits.
private func paddedHex(_ number: Int, _ width: Int) -> String {
  let digits = String(number, radix: 16)
  return String(repeating: "0", count: width - digits.count) + digits
}

@MainActor
@Suite(.temporaryFolder)
struct AppModelTests {
  private let directory: URL
  private let keychain = MasterKeychain(tempStoreSuffix: ".tests." + UUID().uuidString)
  private let api: FakeServerAPI
  private let line: Line
  /// The app's own sync after an edit, the end of an Undo offer, a recheck and a quit's bound come as a test lets them.
  private let time = TestTime()
  private let derivations = DerivationGate()
  private let listReads = DerivationGate()
  private let storePath: URL

  init() throws {
    let folder = try TemporaryFolder.ofThisTest()
    directory = folder.url
    let keychain = keychain
    let api = FakeServerAPI(
      directory: directory,
      masterKey: { () async throws(KeychainReadFailure) -> SymmetricKey? in
        try await keychain.masterKey()
      })
    self.api = api
    // A sync the model started can outlive the test, and the fake server writes its files for each call.
    folder.atTheTestsEnd { await api.stop() }
    let derivations = derivations
    folder.atTheTestsEnd { await derivations.open() }
    let listReads = listReads
    folder.atTheTestsEnd { await listReads.open() }
    line = Line(to: api)
    storePath = directory.appendingPathComponent("notes.sqlite")
  }

  @Test func theFakeServerRefusesANoteIDTheServerRefuses() async throws {
    let id = "0B79EC50-1111-4FBD-8654-4566A6B1A111"
    await #expect(throws: NotesAPIError.badRequest) {
      try await api.putNote(
        id: id, base: .none, sameAsBase: false, content: .live(Data([1])), epoch: "e1")
    }
    #expect(await api.row(id) == nil, "the fake stored a row under \(id)")
  }

  @Test func aStoppedFakeServerAnswersNothingAndWritesNothing() async throws {
    _ = try await api.changes(since: 0)
    let served = directory.appendingPathComponent("fake-server-changes-served")
    try FileManager.default.removeItem(at: served)
    await api.stop()
    await #expect(throws: NotesAPIError.network) { try await api.changes(since: 0) }
    await #expect(throws: NotesAPIError.network) {
      try await api.putNote(
        id: UUID().uuidString.lowercased(), base: .none, sameAsBase: false, content: .deleted,
        epoch: "e1")
    }
    await #expect(throws: NotesAPIError.network) { try await api.keyring() }
    await #expect(throws: NotesAPIError.network) {
      try await api.putKeyring(baseVersion: 0, blob: Data([1]), epoch: "e1")
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [])
  }

  @Test func theFakeServerAppliesScriptedEditsInTheOrderOfTheirIDs() async throws {
    await keychain.save(SymmetricKey(size: .bits256))
    defer { keychain.delete() }
    let ids = (0..<8).map { paddedHex($0, 8) + "-0000-4000-8000-000000000000" }
    var notes: [String: Any] = [:]
    for (index, id) in ids.enumerated() {
      notes[id] = [
        "versions": ["e1": 1], "saveNumber": 1, "seq": index + 1, "deleted": false, "blob": "AQ==",
        "updatedAt": 1,
      ]
    }
    let state: [String: Any] = [
      "notes": notes, "keyringVersion": 0, "lastSeq": ids.count, "holdKeyringRead": false,
      "holdKeyringPut": false, "holdSecondPage": false,
      "edits": Dictionary(uniqueKeysWithValues: ids.map { ($0, "edited") }),
      "locks": [String: Any](),
    ]
    try JSONSerialization.data(withJSONObject: state).write(
      to: directory.appendingPathComponent("fake-server.json"))

    let edited = try await api.changes(since: ids.count)
    #expect(
      edited.notes.map(\.id) == ids,
      "the scripted edits took their seqs in another order than their ids'")
  }

  /// No two edits are of one millisecond by it: a trigger tells a write that keeps the edit's date by that alone.
  private static func clockThatNeverStands() -> @Sendable () -> Int {
    let last = OSAllocatedUnfairLock(initialState: 0)
    return {
      last.withLock {
        $0 = max($0 + 1, millisecondsSince1970())
        return $0
      }
    }
  }

  private func launched(
    password: Password = "pw", now: @escaping @Sendable () -> Int = millisecondsSince1970
  ) async throws -> AppModel {
    let model = try await openModel(keychain: keychain, now: now)
    await model.start()
    await model.beginSetup(password: password)
    guard screen(model) == "ready" else {
      throw DidNot(
        "the setup ended on \(screen(model)): \(formFailure(model)?.text ?? "no sentence")")
    }
    return model
  }

  private func relaunched(idiom: Idiom = .phone) async throws -> AppModel {
    let model = try await openModel(keychain: keychain, idiom: idiom)
    await model.start()
    guard screen(model) == "ready" else { throw DidNot("the relaunch ended on \(screen(model))") }
    return model
  }

  /// The caller deletes the Keychain item.
  private func device(_ name: String) async throws -> (model: AppModel, keychain: MasterKeychain) {
    let keychain = MasterKeychain(tempStoreSuffix: ".tests." + UUID().uuidString)
    return (try await openModel(keychain: keychain, in: name), keychain)
  }

  private func openModel(
    keychain: MasterKeychain, idiom: Idiom = .phone, in folder: String? = nil,
    now: @escaping @Sendable () -> Int = millisecondsSince1970
  ) async throws -> AppModel {
    let storeFolder = folder.map { directory.appendingPathComponent($0) } ?? directory
    try FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
    return AppModel(
      api: line,
      store: try await openStore(at: storeFolder.appendingPathComponent("notes.sqlite")),
      keychain: keychain, idiom: idiom, now: now, runAfter: time.runAfter,
      timeGoneBy: { [time] in time.now },
      beforeDerivation: { [derivations] in await derivations.pass() },
      beforeListRead: { [listReads] in await listReads.pass() })
  }

  private func screen(_ model: AppModel) -> String {
    switch model.route {
    case .launching: "launching"
    case .noConnection: "noConnection"
    case .setup: "setup"
    case .unlock: "unlock"
    case .notes: "ready"
    case .ending: "ending"
    }
  }

  private func unlockPrompt(_ model: AppModel) -> Message? {
    guard case .unlock(let prompt, _, _) = model.route else { return nil }
    return prompt.prompt
  }

  /// The setup or unlock form's red line.
  private func formFailure(_ model: AppModel) -> Message? {
    switch model.route {
    case .setup(let form), .unlock(_, _, let form):
      return form.failure
    case .launching, .noConnection, .notes, .ending:
      return nil
    }
  }

  private func noted(_ model: AppModel, _ text: String) async throws -> String {
    await model.openNewNote()
    guard let id = model.selectedNoteID else {
      throw DidNot("New Note selected nothing to type into")
    }
    try await edit(text, into: id, of: model)
    return id
  }

  /// The keystroke that leaves the open note's editor holding `text`.
  private func type(_ text: String, into id: String, of model: AppModel) throws {
    guard model.selectedNoteID == id, let detail = model.detail, let shown = detail.text else {
      throw DidNot("the note typed into is not open in the editor")
    }
    model.editTyped(id: id, in: model.editedNote, from: shown, to: text)
  }

  /// The same, once the store has taken it, refused it or dropped it.
  private func edit(_ text: String, into id: String, of model: AppModel) async throws {
    try type(text, into: id, of: model)
    await model.settled()
  }

  /// The press of Delete in the list, once its note is deleted or the screen says why it is not.
  private func delete(_ note: Note, of model: AppModel) async {
    model.pressDelete(note)
    await model.settled()
  }

  /// True when the change ended by closing its form.
  @discardableResult
  private func change(_ model: AppModel, current: Password, new: Password) async -> Bool {
    model.openChangeForm()
    await model.changePassword(current: current, new: new)
    return model.changeForm?.isShown == false
  }

  private func locked(_ model: AppModel, id: String) async throws {
    model.pressLock()
    try await waitUntil("the seal") {
      model.selectedNote?.isLocked == true && model.lockPress == nil
    }
    // The press ends as its note is shown locked, and the sync that follows it is asked for after that
    await model.settled()
  }

  /// The store as a second process would reach it, opened by its first use and held to the test's end: a write it
  /// makes is queued before the test's next suspension, so nothing that waits for the main actor reads past it.
  private let heldStore = OSAllocatedUnfairLock<LocalStore?>(initialState: nil)

  private func otherStore() async throws -> LocalStore {
    if let store = heldStore.withLock({ $0 }) { return store }
    let store = try await openStore(at: storePath)
    heldStore.withLock { $0 = store }
    return store
  }

  private func storedRows() async throws -> [Note] {
    try await otherStore().notes()
  }

  private func stored(_ id: String) async throws -> Note? {
    try await storedRows().first { $0.id == id }
  }

  /// Another device's text in the store's row of `id`, as a pull leaves it, past the model.
  private func editInTheStore(_ id: String, from held: String, to text: String) async throws {
    let answer = try await otherStore().writeEdit(
      id: id, .plain(text), typedOver: .text(held), bringsBack: false,
      now: millisecondsSince1970(), timeZone: .gmt)
    guard case .written(_, _, replacedIn: nil) = answer else {
      throw DidNot("another device's text did not come into the store: \(answer)")
    }
  }

  /// Deletes what the store holds under `id`, past the model.
  private func deleteInTheStore(_ id: String) async throws {
    let held = try #require(try await stored(id)).content
    let answer = try await otherStore().deleteNote(
      id: id, shown: held, now: millisecondsSince1970())
    guard case .deleted = answer else { throw DidNot("the delete in the store: \(answer)") }
  }

  private func refuseWrites() async throws {
    for event in ["INSERT", "UPDATE", "DELETE"] {
      try await exec(
        "CREATE TRIGGER refuse_\(event) BEFORE \(event) ON notes BEGIN SELECT RAISE(ABORT, 'refused'); END"
      )
    }
  }

  private func allowWrites() async throws {
    try await exec(
      "DROP TRIGGER refuse_INSERT", "DROP TRIGGER refuse_UPDATE", "DROP TRIGGER refuse_DELETE")
  }

  private func keyringVersion() async throws -> Int? {
    guard case .present(let keyring) = try await api.keyring().keyring else { return nil }
    return keyring.version
  }

  /// The store's file through a connection of the test's own, closed once `work` returns or throws.
  private func withFile<T>(_ work: (SQLiteDatabase) async throws -> T) async throws -> T {
    let db = try SQLiteDatabase(path: storePath.path, file: .mustExist)
    do {
      let value = try await work(db)
      await db.close()
      return value
    } catch {
      await db.close()
      throw error
    }
  }

  /// Statements on the store's file from outside the store, in one write.
  private func exec(_ statements: String...) async throws {
    try await withFile { db in
      try await db.write { tx in
        for statement in statements {
          try tx.execute(SQL(trusted: statement))
        }
      }
    }
  }

  private func scalar(_ sql: String) async throws -> Int {
    try await withFile { db in
      let value: Int = try await db.read { tx in try tx.value(SQL(trusted: sql)) } ?? 0
      return value
    }
  }

  private func rowCount(_ id: String) async throws -> Int {
    try await scalar("SELECT COUNT(*) FROM notes WHERE id = '\(id)'")
  }

  private func tombstoneCount(_ id: String) async throws -> Int {
    try await scalar("SELECT COUNT(*) FROM notes WHERE id = '\(id)' AND deleted = 1")
  }

  @Test
  func aRefusedWriteKeepsTheTypingOnScreenAndSaysSoUnderTheNoteUntilAWriteLands() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "typed")
    try await refuseWrites()

    try await edit("typed more", into: id, of: model)
    _ = try #require(model.selectedNote)
    #expect(model.detail?.text == "typed more")
    #expect(model.noteStoreFailure == Message.couldNotEdit)
    #expect(try await stored(id)?.text == "typed", "the refused write landed")

    try await allowWrites()
    try await edit("typed more!", into: id, of: model)
    #expect(model.storeFailures.isEmpty)
    #expect(try await stored(id)?.text == "typed more!")
    _ = try #require(model.selectedNote)
    #expect(
      model.detail?.text == "typed more!", "the refused typing is shown over the write that landed")

    try await edit("kept on screen", into: id, of: model)
    try await refuseWrites()
    try await edit("kept on screen, refused", into: id, of: model)
    model.select(nil)
    await model.settled()
    model.select(id)
    await model.settled()
    #expect(model.noteStoreFailure == nil)
    _ = try #require(model.selectedNote)
    #expect(model.detail?.text == "kept on screen")
  }

  @Test
  func aKeystrokeOverANoteLockedMeanwhileShowsTheLockAndEndsARefusedEditsSentence() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "typed")
    try await refuseWrites()
    try await edit("typed more", into: id, of: model)
    try await allowWrites()
    let sealed = try NotesCrypto.sealLockedNote(
      "typed", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealed }.isSealed)

    try await edit("typed more!", into: id, of: model)
    #expect(model.noteStoreFailure == nil, "the text is saved and the sentence says it is not")
    _ = try #require(model.selectedNote)
    #expect(model.detail?.lockedLine != nil, "the note locked meanwhile is shown in an editor")
    #expect(try await stored(id)?.blob == sealed, "the keystroke over the lock wrote")
    #expect(copiedTexts(model) == ["typed more!"])
  }

  @Test
  func aRefusedCreateAndDeleteSaySoInTheAttentionLineAndLeaveTheList() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "one")
    try await refuseWrites()

    await model.openNewNote()
    #expect(model.storeFailures.last == .create, "the store's refusal lost the attempt it refused")
    #expect(model.attentionLine == .storeFailure(Message.couldNotCreate))
    #expect(model.noteStoreFailure == nil)
    #expect(try await storedRows().count == 1)

    await delete(try #require(model.notes.first), of: model)
    #expect(model.storeFailures.last == .delete, "the store's refusal lost the attempt it refused")
    #expect(model.attentionLine == .storeFailure(Message.couldNotDelete))
    #expect(try await stored(id) != nil, "the refused delete removed the row")
    #expect(model.undoOffer == nil)
  }

  @Test
  func aRefusedUndoKeepsTheOfferAndSaysSoInTheAttentionLine() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "one")
    await delete(try #require(model.notes.first), of: model)
    let offer = try #require(model.undoOffer)
    try await refuseWrites()

    model.undoDelete()
    await model.settled()
    #expect(model.undoOffer?.isRefused == true)
    #expect(model.attentionLine == .storeFailure(Message.couldNotUndo))
    let again = try #require(model.undoOffer, "the refused restore withdrew the offer")
    #expect(again.token != offer.token, "the first offer's timer ends the one made again")
    #expect(try await stored(id) == nil, "the refused restore wrote the row")

    try await allowWrites()
    model.undoDelete()
    await model.settled()
    #expect(model.undoOffer == nil)
    #expect(model.storeFailures.isEmpty)
    #expect(try await stored(id)?.text == "one")
  }

  /// Undo was pressed before the turn of another note's delete, which makes an offer of its own.
  @Test
  func aRefusedUndoStandsInThePlaceOfAnotherNotesOfferAndEndsByNoTimer() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let one = try await noted(model, "one")
    let two = try await noted(model, "two")
    await delete(try #require(model.notes.first { $0.id == one }), of: model)
    let release = holdTheActs(of: model)
    model.pressDelete(try #require(model.notes.first { $0.id == two }))
    model.undoDelete()
    try await exec(
      "CREATE TRIGGER refuse_insert BEFORE INSERT ON notes BEGIN SELECT RAISE(ABORT, 'refused'); END"
    )
    release()
    await model.settled()
    try #require(try await stored(two) == nil, "the other note was not deleted")
    #expect(model.attentionLine == .storeFailure(.couldNotUndo))
    #expect(model.undoOffer?.note.id == one, "Try again is said beside another note's Undo")

    await model.openNewNote()
    #expect(model.storeFailures.last == .create)
    #expect(
      model.attentionLine == .storeFailure(.couldNotUndo),
      "a refused New Note is said beside the Undo of a delete")
    await time.pass(Waits.standard.undoOffer * 2)
    #expect(model.attentionLine == .storeFailure(.couldNotUndo))
    try await exec("DROP TRIGGER refuse_insert")
    model.undoDelete()
    await model.settled()
    #expect(try await stored(one)?.text == "one")
    #expect(model.attentionLine == .storeFailure(.couldNotCreate))
  }

  @Test
  func aRefusedReadKeepsTheListAsItWasAndSaysSoUnderTheOpenNote() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "kept")
    try await exec("DROP TABLE notes")

    await model.syncNow()
    #expect(model.storeFailures.last == .read, "the store's refusal lost the attempt it refused")
    #expect(model.noteStoreFailure == Message.couldNotRead)
    #expect(model.notes.map(\.text) == ["kept"], "the refused read changed the list")
  }

  @Test
  func aRefusedReadWithNoNoteOpenSaysSoInTheAttentionLine() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "kept")
    model.select(nil)
    await model.settled()
    try await exec("DROP TABLE notes")
    // Offline, the sync says nothing of its own, which would stand over the read's sentence.
    await line.set(.keyringReadsFail)

    await model.syncNow()
    #expect(model.storeFailures.last == .read, "the store's refusal lost the attempt it refused")
    #expect(
      model.noteStoreFailure == nil, "the read's sentence stands under a note that is not open")
    #expect(
      model.attentionLine == .storeFailure(Message.couldNotRead),
      "the read's sentence is nowhere with no note open")
  }

  @Test
  func theKeychainAndTheDamagedRecordSentencesAreTheSameOnEveryScreen() async throws {
    defer { keychain.delete() }
    let unreadable = Sync(
      store: try await otherStore(), api: api, locale: .autoupdatingCurrent,
      calendar: .autoupdatingCurrent,
      now: millisecondsSince1970,
      masterKey: { () throws(KeychainReadFailure) -> SymmetricKey? in
        throw KeychainReadFailure.unreadable
      })
    guard case .failed(let keychainSentence) = await unreadable.syncNow() else {
      throw DidNot("a Keychain read that fails did not fail the sync")
    }
    #expect(keychainSentence == Message.unlockKeychainUnreadable.text)

    _ = try await launched()
    try await api.replaceKeyring(with: Data("AAAA".utf8))
    let keychain = keychain
    let damaged = Sync(
      store: try await otherStore(), api: api, locale: .autoupdatingCurrent,
      calendar: .autoupdatingCurrent,
      now: millisecondsSince1970,
      masterKey: { () async throws(KeychainReadFailure) -> SymmetricKey? in
        try await keychain.masterKey()
      })
    guard case .failed(let recordSentence) = await damaged.syncNow() else {
      throw DidNot("a keyring that does not parse did not fail the sync")
    }
    #expect(recordSentence == Message.keyringUnusable.text)
  }

  @Test
  func aRelockOfAnOpenCopyWritesNothing() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))
    try await edit("edited", into: id, of: model)
    let edited = try #require(try await stored(id))

    model.pressLock()
    await model.settled()
    #expect(!model.isOpen(id))
    #expect(model.detail == .lockedLook(LockedLine()))
    let after = try #require(try await stored(id))
    #expect(after.updatedAt == edited.updatedAt, "the relock stamped the row")
    #expect(after.blob == edited.blob, "the relock wrote a blob")
  }

  /// The edit lands from a second connection as the last of the lock's two derivations waits. A text read before that is the
  /// old one, and a lock that sealed it is seen; one read between that derivation's end and the seal's write is not.
  @Test
  func anotherDevicesEditThatLandsWhileTheLockIsWorkingIsTheTextThatIsSealed() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")

    await derivations.close()
    model.pressLock()
    try await waitUntil("the look at the password") { await derivations.heldCount == 1 }
    await derivations.letTheHeldGoOn()
    try await waitUntil("the making of the note's key") { await derivations.heldCount == 1 }
    try await editInTheStore(id, from: "secret", to: "edited elsewhere")
    await derivations.open()
    try await waitUntil("the press's end") { model.lockPress == nil }
    let blob = try #require(try await stored(id)?.blob, "the lock sealed nothing")
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw").text == "edited elsewhere")
  }

  /// Without its key the device cannot tell whose record the server holds, and tries no password on it.
  @Test
  func aLockPressedOnceTheKeyIsGoneSealsNothingAndSaysSo() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    keychain.delete()

    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(model.lockPress == LockPress(noteID: id, failure: .couldNotLock))
    #expect(try await stored(id)?.text == "secret", "a lock with no key to tell the record by")
  }

  @Test
  func aLockStillWorkingWhenTheKeyIsGoneSealsNothing() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")

    await derivations.close()
    model.pressLock()
    try await waitUntil("the lock's derivation") { await derivations.heldCount == 1 }
    // Gone only now: a press that finds no key ends before any derivation
    keychain.delete()
    try await waitUntilEnded("the sync that finds no key") { await model.syncNow() }
    guard screen(model) == "unlock" else {
      throw DidNot("the key that is gone did not bring the unlock screen up")
    }
    #expect(model.lockPress == nil, "the press's working state outlived its session")
    try await everythingWritten(by: model) { await derivations.open() }
    #expect(
      try await stored(id)?.text == "secret", "a lock that outlived its session sealed the note")
    #expect(!model.hasVerifiedPassword, "a lock that outlived its session kept its password")
  }

  /// The edits wait as the sync finds the key gone; the last of them are words the editor hands over only when asked.
  @Test(arguments: [false, true])
  func whatWasTypedBeforeTheKeyIsFoundGoneIsWrittenBeforeTheSessionEnds(isOpenLockedNote: Bool)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id =
      isOpenLockedNote ? try await openLocked(model, "secret") : try await noted(model, "secret")
    keychain.delete()
    let release = holdTheActs(of: model)
    try type("secret, typed on", into: id, of: model)
    var isAsked = false
    let editor = Composing {
      isAsked = true
      model.editTyped(
        id: id, in: model.editedNote, from: "secret, typed on",
        to: "secret, typed on 注音")
    }
    model.editor = editor

    let sync = Task { await model.syncNow() }
    try await waitUntil("the sync's answer") { isAsked || screen(model) != "ready" }
    release()
    await sync.value
    await model.settled()
    #expect(screen(model) == "unlock")
    let text =
      isOpenLockedNote ? try await sealedText(id) : try await stored(id)?.text ?? "no text"
    #expect(text == "secret, typed on 注音", "what was typed went with the session")
    withExtendedLifetime(editor) {}
  }

  /// The words come while the end waits for the edits before them.
  @Test(arguments: [false, true])
  func wordsBegunWhileTheSessionsEndWaitsAreWrittenBeforeItEnds(isOpenLockedNote: Bool)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id =
      isOpenLockedNote ? try await openLocked(model, "secret") : try await noted(model, "secret")
    keychain.delete()
    let release = holdTheActs(of: model)
    var isAsked = false
    let editor = Composing { isAsked = true }
    model.editor = editor
    let sync = Task { await model.syncNow() }
    try await waitUntil("the sync's answer") { isAsked || screen(model) != "ready" }

    editor.words = {
      model.editTyped(
        id: id, in: model.editedNote, from: "secret", to: "secret 注音")
    }
    release()
    await sync.value
    await model.settled()
    #expect(screen(model) == "unlock")
    let text =
      isOpenLockedNote ? try await sealedText(id) : try await stored(id)?.text ?? "no text"
    #expect(text == "secret 注音", "the words went with the session")
  }

  /// Calls `release`, which lets go on what the test holds of `model`'s work, and returns once no act, no Lock press and no
  /// password change is left, of an ended session's too.
  private func everythingWritten(by model: AppModel, after release: () async -> Void) async throws {
    let quit = try #require(
      model.finishWritingBeforeQuit(), "the model says that it has nothing to write, and it is held"
    )
    await release()
    await quit.value
  }

  /// A quit's wait, run beside the test, which says when it is over and how many acts were left then.
  @MainActor
  private final class QuitWait {
    private(set) var actsLeftAtItsEnd: Int?

    init(_ wait: Task<Void, Never>, of model: AppModel) {
      Task {
        await wait.value
        actsLeftAtItsEnd = model.actsLeft
      }
    }
  }

  @Test
  func aQuitWaitsForWhatWasTypedAndForTheWordsStillBeingComposed() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    #expect(model.finishWritingBeforeQuit() == nil, "a quit with nothing to write waits")
    let release = try await holdTheWriter()
    try type("Ab", into: id, of: model)
    let editor = Composing {
      model.editTyped(id: id, in: .plain, from: "Ab", to: "Ab 注音")
    }
    model.editor = editor

    let quit = QuitWait(
      try #require(
        model.finishWritingBeforeQuit(), "the quit goes on over an edit that waits"), of: model)
    // Asked for by the wait alone, once what is typed by now is written: no other thing asks after the quit's press
    editor.words = {
      model.editTyped(id: id, in: .plain, from: "Ab 注音", to: "Ab 注音 ㄅㄆ")
    }
    release()
    try await waitUntil("the quit's end") { quit.actsLeftAtItsEnd != nil }
    #expect(quit.actsLeftAtItsEnd == 0, "the quit's wait ended before the write did")
    #expect(
      try await stored(id)?.text == "Ab 注音 ㄅㄆ", "words begun while the quit waited were lost")
  }

  @Test
  func aQuitGivesUpOnActsThatDoNotEndAndTheLogSaysSo() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "written before")
    let id = try await noted(model, "A")
    // The sync of what was written before comes first: it is no part of what the quit waits for
    await time.pass(Waits.standard.syncDelay)
    let release = holdTheActs(of: model)
    defer { release() }
    try type("private word", into: id, of: model)
    let log = SystemLog(of: "store")

    let quit = QuitWait(try #require(model.finishWritingBeforeQuit()), of: model)
    await time.pass(Waits.standard.quit)
    try await waitUntil("the quit's bound") { quit.actsLeftAtItsEnd != nil }
    #expect(quit.actsLeftAtItsEnd == 2)
    let said = try await log.lines(with: "the quit's line") {
      $0.contains("did not end in time: waited 15.0 seconds; acts left: 2;")
        && $0.contains("typing was not written: \(id)")
    }
    #expect(!said.contains { $0.contains("private word") })
  }

  /// The time that iOS gives an app out of sight, as the model asks for it and gives it back.
  @MainActor
  private final class TimeOutOfSight {
    private(set) var asked = 0
    private(set) var givenBack = 0
    private(set) var isUp: (@MainActor () -> Void)?

    func ask(_ isUp: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
      asked += 1
      self.isUp = isUp
      return { self.givenBack += 1 }
    }
  }

  @Test
  func theAppHoldsTimeOutOfSightUntilWhatWasTypedIsWritten() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    let ios = TimeOutOfSight()
    model.finishWritingOutOfSight(ios.ask)
    #expect(ios.asked == 0, "time is asked for with nothing to write")

    let release = try await holdTheWriter()
    try type("Ab", into: id, of: model)
    model.finishWritingOutOfSight(ios.ask)
    // The app is told that it is inactive, and then that it is in the background
    model.finishWritingOutOfSight(ios.ask)
    #expect(ios.asked == 1)
    #expect(ios.givenBack == 0, "the time went back over an edit that waits")
    release()
    try await waitUntil("the time's return") { ios.givenBack == 1 }
    #expect(try await stored(id)?.text == "Ab")

    try type("Abc", into: id, of: model)
    model.finishWritingOutOfSight(ios.ask)
    #expect(ios.asked == 2, "the app leaves the screen again with something to write")
    try await waitUntil("the time's return") { ios.givenBack == 2 }
  }

  /// Nothing of it is sent as the app leaves. Sent later, with the time given back, it could end between the server's new
  /// password and the locked notes.
  @Test
  func theAppHoldsTimeOutOfSightForAPasswordChangeFromItsPressOn() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await line.holdNextKeyringRead()
    model.openChangeForm()
    let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change at its read") { await line.heldReadCount == 1 }
    let ios = TimeOutOfSight()
    model.finishWritingOutOfSight(ios.ask)
    #expect(ios.asked == 1, "the app is stopped over a change that goes on")

    await line.releaseHeldRead()
    try await waitUntil("the time's return") { ios.givenBack == 1 }
    #expect(model.changeForm?.isWorking == false, "the time went back while the change ran")
    await attempt.value
    let blob = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
  }

  @Test
  func timeOutOfSightThatIsUpIsGivenBackOnceAndTheLogSaysWhatWasLeft() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    let release = holdTheActs(of: model)
    try type("private word", into: id, of: model)
    let log = SystemLog(of: "store")
    let ios = TimeOutOfSight()
    model.finishWritingOutOfSight(ios.ask)

    let timeIsUp = try #require(ios.isUp)
    timeIsUp()
    #expect(ios.givenBack == 1, "iOS ends an app that keeps its time")
    let said = try await log.lines(with: "the line of its end") {
      $0.contains(
        "iOS stops the app over what did not end in time: waited 0.0 seconds; acts left: 2;")
        && $0.contains("typing was not written: \(id)")
    }
    #expect(!said.contains { $0.contains("private word") })
    release()
    await model.settled()
    #expect(try await stored(id)?.text == "private word")
    #expect(ios.givenBack == 1)
  }

  /// What is typed names the note by which the line is told from another test's.
  @Test(arguments: [false, true])
  func timeThatIsUpOverAPasswordChangeThatHasSentNothingSaysSoInTheLog(isAQuit: Bool) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await time.pass(Waits.standard.syncDelay)
    await line.holdNextKeyringRead()
    let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change at its read") { await line.heldReadCount == 1 }
    let release = holdTheActs(of: model)
    try type("Ab", into: id, of: model)
    let log = SystemLog(of: "store")

    if isAQuit {
      let quit = QuitWait(try #require(model.finishWritingBeforeQuit()), of: model)
      await time.pass(Waits.standard.quit)
      try await waitUntil("the quit's bound") { quit.actsLeftAtItsEnd != nil }
    } else {
      let ios = TimeOutOfSight()
      model.finishWritingOutOfSight(ios.ask)
      let timeIsUp = try #require(ios.isUp)
      timeIsUp()
    }
    _ = try await log.lines(with: "the line of its end") {
      $0.contains("typing was not written: \(id)")
        && $0.contains("still moving the locked notes: false")
        && $0.contains("a password change was asked for and had sent nothing yet: true")
    }
    release()
    await line.releaseHeldRead()
    await attempt.value
  }

  @Test(arguments: [true, false])
  func aQuitWaitsForALockPressThatIsAtWork(sessionHoldsPassword: Bool) async throws {
    defer { keychain.delete() }
    var model = try await launched()
    let id = try await noted(model, "secret")
    if !sessionHoldsPassword {
      model = try await relaunched()
      model.select(id)
      await model.settled()
    }
    await line.holdNextKeyringRead()
    model.pressLock()
    if !sessionHoldsPassword {
      #expect(model.finishWritingBeforeQuit() == nil, "a sheet nobody answered holds the quit")
      let asked = model
      Task { await asked.submitLockSheet(noteID: id, password: "pw") }
    }
    try await waitUntil("the press at the record") { await line.heldReadCount == 1 }

    let quit = QuitWait(
      try #require(
        model.finishWritingBeforeQuit(), "the quit goes on over a lock that is not written"),
      of: model)
    await line.releaseHeldRead()
    try await waitUntil("the quit's end") { quit.actsLeftAtItsEnd != nil }
    #expect(try await sealedText(id) == "secret")
  }

  @Test
  func aQuitThatGivesUpOnALockPressSaysThatTheLockWasNotWritten() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "private word")
    // The sync of what was written before comes first: it is no part of what the quit waits for
    await time.pass(Waits.standard.syncDelay)
    await line.holdNextKeyringRead()
    model.pressLock()
    try await waitUntil("the press at the record") { await line.heldReadCount == 1 }
    let log = SystemLog(of: "store")

    let quit = QuitWait(try #require(model.finishWritingBeforeQuit()), of: model)
    await time.pass(Waits.standard.quit)
    try await waitUntil("the quit's bound") { quit.actsLeftAtItsEnd != nil }
    #expect(try await stored(id)?.isLocked == false)
    let said = try await log.lines(with: "the quit's line") {
      $0.contains("did not end in time: waited 15.0 seconds; acts left: 0;")
        && $0.contains("typing was not written: none")
        && $0.contains("lock was not written: \(id)")
    }
    #expect(!said.contains { $0.contains("private word") })
    await line.releaseHeldRead()
  }

  /// The press has ended by then, and the note is shown locked: what is waited for is the clear of the store's files.
  @Test(arguments: [false, true])
  func timeThatIsUpOverTheClearOfALockedNotesTextNamesTheNoteAndHowLongWasWaited(isAQuit: Bool)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "private word")
    await time.pass(Waits.standard.syncDelay)
    let release = try await holdTheClears()
    try await locked(model, id: id)
    try #require(try storeFiles(at: storePath, holding: "private word") != [])
    let log = SystemLog(of: "store")

    if isAQuit {
      let quit = QuitWait(
        try #require(model.finishWritingBeforeQuit(), "the quit goes on over the clear"), of: model)
      try await time.endTheLastWait(of: Waits.standard.quit)
      try await waitUntil("the quit's bound") { quit.actsLeftAtItsEnd != nil }
    } else {
      let ios = TimeOutOfSight()
      model.finishWritingOutOfSight(ios.ask)
      let timeIsUp = try #require(ios.isUp, "the app is stopped over the clear")
      await time.pass(.seconds(1))
      timeIsUp()
    }
    let said = try await log.lines(with: "the line of its end") {
      $0.contains("the store's files: \(id);")
    }
    let line = try #require(said.first { $0.contains("the store's files: \(id);") })
    #expect(
      line.hasPrefix(
        isAQuit
          ? "the app quits over what did not end in time: waited 15.0 seconds; acts left: 0;"
          : "iOS stops the app over what did not end in time: waited 1.0 seconds; acts left: 0;"),
      "\(line)")
    #expect(line.contains("lock was not written: none;"), "a note that is locked is said not to be")
    #expect(!said.contains { $0.contains("private word") })
    try await release()
  }

  @Test
  func aQuitThatGivesUpNamesTheNoteOfAnEditTypedAfterTheSessionsEnd() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    keychain.delete()
    await model.syncNow()
    try #require(screen(model) == "unlock")
    let release = holdTheActs(of: model)
    model.editTyped(id: id, in: .plain, from: "A", to: "private word")
    defer { release() }
    let log = SystemLog(of: "store")

    let quit = QuitWait(try #require(model.finishWritingBeforeQuit()), of: model)
    await time.pass(Waits.standard.quit)
    try await waitUntil("the quit's bound") { quit.actsLeftAtItsEnd != nil }
    let said = try await log.lines(with: "the quit's line") {
      $0.contains("typing was not written: \(id)")
    }
    #expect(!said.contains { $0.contains("private word") })
  }

  /// The key reaches the editor once the session has ended, before its view is gone: its edit has its turn in the next
  /// session.
  @Test(arguments: [false, true])
  func anEditTypedOnceItsSessionIsGoneIsWrittenIntoItsNote(isOpenLockedNote: Bool) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id =
      isOpenLockedNote ? try await openLocked(model, "secret") : try await noted(model, "secret")
    // The editor's view has it from its last update
    let edited = model.editedNote
    keychain.delete()
    await model.syncNow()
    try #require(screen(model) == "unlock")
    let release = holdTheActs(of: model)
    model.editTyped(
      id: id, in: edited, from: "secret", to: "private word")
    await model.unlock(with: "pw")
    try #require(screen(model) == "ready")

    release()
    await model.settled()
    if isOpenLockedNote {
      #expect(try await sealedText(id) == "private word")
      #expect(try await storedRows().count == 1)
    } else {
      #expect(try await stored(id)?.text == "private word")
      #expect(model.notes.first { $0.id == id }?.text == "private word")
    }
  }

  /// The seal's write is an act that waits as the sync finds the key gone: the password it is under is the account's still.
  @Test
  func aLockWhoseWriteWaitsAsTheKeyIsFoundGoneIsWrittenBeforeTheSessionEnds() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    let release = holdTheActs(of: model)
    model.pressLock()
    try await waitUntil("the seal's turn asked for") { model.actsLeft == 2 }
    keychain.delete()
    var isAsked = false
    let editor = Composing { isAsked = true }
    model.editor = editor
    let sync = Task { await model.syncNow() }
    try await waitUntil("the sync's answer") { isAsked || screen(model) != "ready" }

    release()
    await sync.value
    await model.settled()
    #expect(screen(model) == "unlock")
    #expect(try await sealedText(id) == "secret", "the press was dropped with the session")
  }

  @Test
  func aKeystrokeOnANoteLockedMeanwhileIsKeptInACopyAndTheBlobStands() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    let blob = try NotesCrypto.sealLockedNote(
      "secret", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in blob }.isSealed)

    await derivations.close()
    try type("secret, typed over the lock", into: id, of: model)
    try await waitUntil("the end of the edit") { model.actsLeft == 0 }
    let row = try #require(try await stored(id))
    #expect(row.blob == blob)
    #expect(row.text == nil)
    #expect(copiedTexts(model) == ["secret, typed over the lock"])
    #expect(model.storeFailures.isEmpty)
    #expect(model.selectedNote?.isLocked == true, "the screen still shows the note as plain")
    #expect(model.detail == .opening(LockedLine(isWorking: true)))
    await derivations.open()
  }

  @Test
  func aLockedNoteThatDoesNotOpenUnderTheCurrentPasswordIsLeftAndNamedAndTheChangeGoesThrough()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let stubborn = try await noted(model, "sealed elsewhere")
    let sealedElsewhere = try NotesCrypto.sealLockedNote(
      "sealed elsewhere",
      key: NotesCrypto.makeLockedNoteKey(password: "another password 12"))
    try #require(
      try await otherStore().sealPlainNote(id: stubborn, now: 1) { _ in sealedElsewhere }.isSealed)
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let left = try #require(try await stored(stubborn))

    #expect(await change(model, current: "pw", new: "pw2"))
    #expect(model.changeForm?.failure == nil, "the change ended and the form has something to say")
    #expect(model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [left.updatedAt])))
    guard case .present(let keyring) = try await api.keyring().keyring else {
      throw DidNot("the server holds no keyring")
    }
    #expect(keyring.version == 2, "the note that does not open stopped the change")
    _ = try NotesCrypto.unwrapKeyring(keyring.blob, password: "pw2")
    #expect(model.hasVerifiedPassword)
    #expect(!model.hasPendingCommit)
    #expect(
      try await stored(stubborn)?.blob == sealedElsewhere, "the note that does not open was written"
    )
    let moved = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(moved, password: "pw2").text == "secret")
  }

  @Test
  func theLeftNotesSentenceStandsThroughAChangeThatFailsAndIsRemadeWhenOneFinishes() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    let named = AttentionLine.leftNotes(LeftNotes(ofAKnownForm: [left.updatedAt]))
    #expect(model.attentionLine == named)

    await line.set(.keyringReadsFail)
    #expect(await change(model, current: "pw2", new: "pw3") == false)
    #expect(
      model.attentionLine == named, "an attempt that could not reach the server took the sentence")
    await line.set(.none)
    #expect(await change(model, current: "typo", new: "pw3") == false)
    #expect(model.attentionLine == named, "a typo in the current password took the sentence")

    #expect(await change(model, current: "pw2", new: "pw3"))
    #expect(model.attentionLine == named, "a change that left the note again named nothing")

    let sealedUnder = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw3"))
    let sealedBefore = try #require(try await stored(left.id)?.blob)
    _ = try await otherStore().rewrapLockedBlobs([
      BlobChange(id: left.id, expected: sealedBefore, blob: sealedUnder)
    ])
    #expect(await change(model, current: "pw3", new: "pw4"))
    #expect(model.attentionLine == nil, "a change that moved the note left its sentence")

    #expect(try await relaunched().attentionLine == nil, "the sentence outlived the session")
  }

  @Test
  func deletingANoteTheLeftNotesSentenceNamesTakesTheSentenceAndItsUndoBringsItBack() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    let named = AttentionLine.leftNotes(LeftNotes(ofAKnownForm: [left.updatedAt]))
    #expect(model.attentionLine == named)

    await delete(try #require(model.notes.first { $0.id == left.id }), of: model)
    #expect(model.attentionLine == .undoOffer, "the sentence names a note that is gone")

    model.undoDelete()
    await model.settled()
    #expect(model.attentionLine == named, "the undo brought the row back and not its sentence")
  }

  @Test
  func aLeftNoteTheSyncMovesIsNoLongerNamed() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    await model.syncNow()

    let editedElsewhere = try NotesCrypto.sealLockedNote(
      "edited elsewhere",
      key: NotesCrypto.makeLockedNoteKey(password: "another password 12"))
    try await api.saveElsewhere(left.id, lock: editedElsewhere, updatedAt: left.updatedAt + 60_000)

    await model.syncNow()
    #expect(
      try await stored(left.id)?.updatedAt == left.updatedAt + 60_000,
      "the pull did not move the row")
    #expect(model.attentionLine == nil, "the sentence names a row the sync moved")
  }

  @Test
  func aLeftNoteTheSyncUnlocksIsNoLongerNamed() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    await model.syncNow()
    let masterKey = try #require(try await keychain.masterKey())
    try await api.saveElsewhere(
      left.id, blob: NotesCrypto.encryptNote("opened elsewhere", id: left.id, key: masterKey),
      updatedAt: left.updatedAt)

    await model.syncNow()
    #expect(try await stored(left.id)?.isLocked == false, "the pull did not unlock the row")
    #expect(model.attentionLine == nil, "the sentence names a row that is no longer locked")
  }

  /// The note's text was never on this device's screen.
  private func leftByAChange(_ model: AppModel) async throws -> (id: String, updatedAt: Int) {
    let stubborn = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: stubborn, text: "sealed elsewhere", now: 1)
    let sealedElsewhere = try NotesCrypto.sealLockedNote(
      "sealed elsewhere",
      key: NotesCrypto.makeLockedNoteKey(password: "another password 12"))
    try #require(
      try await otherStore().sealPlainNote(id: stubborn, now: 1) { _ in sealedElsewhere }.isSealed)
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let left = try #require(try await stored(stubborn))

    await change(model, current: "pw", new: "pw2")
    await model.syncNow()
    guard model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [left.updatedAt])) else {
      throw DidNot(
        "the change left no row to ask about: \(model.attentionLine.map(String.init(describing:)) ?? "no sentence")"
      )
    }
    return (stubborn, left.updatedAt)
  }

  @Test
  func theKeyringGoesUpBeforeTheCommitAndARefusedCommitLandsAtTheNextSyncWithNoNetworkOfItsOwn()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let sealedUnderOld = try #require(try await stored(id)?.blob)
    try await refuseWrites()

    #expect(
      await change(model, current: "pw", new: "pw2"),
      "the form stayed over a commit nothing in it retries")
    #expect(try await keyringVersion() == 2)
    #expect(try await stored(id)?.blob == sealedUnderOld, "the refused commit landed")
    #expect(model.changeForm?.failure == nil, "the form was given the kept commit's sentence")
    #expect(model.attentionLine == .changeNotFinished)
    #expect(model.hasPendingCommit)

    try await allowWrites()
    await model.syncNow()
    #expect(!model.hasPendingCommit, "the sync left the kept commit standing")
    #expect(model.attentionLine == nil)
    #expect(try await keyringVersion() == 2, "the retry sent the keyring again")
    let blob = try #require(try await stored(id)?.blob)
    #expect(blob != sealedUnderOld)
    #expect(throws: NotesCrypto.Error.authenticationFailed) {
      try NotesCrypto.unlockLockedNote(sealedUnderOld, password: "pw2")
    }
    _ = try NotesCrypto.unlockLockedNote(blob, password: "pw2")
  }

  @Test
  func aFinishedChangeWhoseCommitIsKeptStartsTheShortSyncThatLandsIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    // The seal's own sync would land the kept commit too: it runs first.
    await time.pass(Waits.standard.syncDelay)
    try await refuseWrites()
    #expect(await change(model, current: "pw", new: "pw2"))
    try #require(model.hasPendingCommit)
    try await allowWrites()

    await time.pass(Waits.standard.syncDelay)
    #expect(!model.hasPendingCommit, "no sync landed the kept commit")
    let blob = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
  }

  @Test
  func aKeptCommitLandsWhenTheAppBecomesActive() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    try await refuseWrites()
    await change(model, current: "pw", new: "pw2")
    try #require(model.hasPendingCommit)
    try await allowWrites()

    await model.appBecameActive()
    try await waitUntil("the kept commit's landing") { !model.hasPendingCommit }
    let blob = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
  }

  @Test
  func aChangeAttemptedWhileACommitIsKeptLandsTheKeptOneFirstAndSendsNothingWhileItCannot()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let sealedUnderOld = try #require(try await stored(id)?.blob)
    try await refuseWrites()
    await change(model, current: "pw", new: "pw2")
    try #require(model.hasPendingCommit)

    #expect(
      await change(model, current: "pw2", new: "pw3") == false,
      "a change ran while a commit was kept")
    #expect(
      try await keyringVersion() == 2, "a change attempted over a kept commit sent the keyring")
    #expect(
      model.changeForm?.failure == Message.changeNotFinished,
      "the form did not say why the change did not run")
    #expect(model.hasPendingCommit)
    #expect(
      try await stored(id)?.blob == sealedUnderOld,
      "a change attempted over a kept commit wrote the row")

    try await allowWrites()
    #expect(await change(model, current: "pw2", new: "pw3"))
    #expect(!model.hasPendingCommit)
    #expect(try await keyringVersion() == 3)
    let blob = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw3").text == "secret")
  }

  @Test
  func aSettleWriteTheStoreRefusesLeavesTheNoteAsItIsNamesItAndTheChangeFinishes() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let arriving = try await noted(model, "arrives sealed")
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let sealedElsewhere = try NotesCrypto.sealLockedNote(
      "arrives sealed", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    await line.beforeNextKeyringPut {
      _ = try await otherStore().sealPlainNote(id: arriving, now: 1) { _ in sealedElsewhere }
    }
    // The trigger waits for a locked row: the seal that brings it in writes a plain one, the settle a locked one.
    try await exec(
      "CREATE TRIGGER refuse_settle BEFORE UPDATE ON notes WHEN OLD.id = '\(arriving)' AND OLD.text IS NULL "
        + "BEGIN SELECT RAISE(ABORT, 'refused'); END")

    #expect(await change(model, current: "pw", new: "pw2"))
    #expect(model.changeForm?.failure == nil, "a note the store kept failed the change")
    let left = try #require(try await stored(arriving))
    #expect(
      model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [left.updatedAt])),
      "the note the store kept is not named")
    #expect(
      try await stored(arriving)?.blob == sealedElsewhere, "the refused write changed the row")
    try await exec("DROP TRIGGER IF EXISTS refuse_settle")
  }

  @Test
  func aChangeWhoseFormIsClosedWhileItIsBeingSentGoesOnAndNamesTheNotesItLeft() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let stubborn = try await noted(model, "sealed elsewhere")
    let sealedElsewhere = try NotesCrypto.sealLockedNote(
      "sealed elsewhere",
      key: NotesCrypto.makeLockedNoteKey(password: "another password 12"))
    try #require(
      try await otherStore().sealPlainNote(id: stubborn, now: 1) { _ in sealedElsewhere }.isSealed)
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let left = try #require(try await stored(stubborn))
    await line.holdNextKeyringPut()

    model.openChangeForm()
    let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    #expect((model.changeForm?.isWorking == true), "the change ended before its PUT")
    model.closeChangeForm()
    #expect((model.changeForm?.isWorking == true), "the form's closing ended the change")

    await line.releaseHeldPut()
    await attempt.value
    #expect(
      model.changeForm?.failure == nil, "a finished change left a sentence for a form that is gone")
    #expect(model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [left.updatedAt])))
    #expect(try await keyringVersion() == 2, "the form's closing kept the keyring from the server")
  }

  @Test
  func aWrongTypedCurrentPasswordKeepsTheSessionsVerifiedPassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    try #require(model.hasVerifiedPassword)

    #expect(await change(model, current: "not it", new: "pw2") == false)
    #expect(model.changeForm?.failure == Message.wrongPassword)
    #expect(
      model.hasVerifiedPassword,
      "a typo in Change Password's current field dropped the session's verified password, which is still right"
    )
    #expect(try await keyringVersion() == 1, "a wrong current password sent the keyring")
  }

  @Test
  func anEmptyNoteLeftBeforeItsFirstUploadIsGone() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    await model.openNewNote()
    let id = try #require(model.selectedNoteID, "New Note selected nothing")

    model.select(nil)
    await model.settled()
    #expect(try await stored(id) == nil, "the empty note's row stayed")
    #expect(model.notes.isEmpty)
    await model.syncNow()
    #expect(model.status == .idle)
    #expect(try await stored(id) == nil)
  }

  @Test
  func anEmptyNoteLeftAndSelectedAgainAtOnceTakesWhatIsTyped() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    await model.openNewNote()
    let id = try #require(model.selectedNoteID, "New Note selected nothing")
    await model.settled()
    let release = holdTheActs(of: model)
    model.select(other)
    model.select(id)
    try type("typed", into: id, of: model)

    release()
    await model.settled()
    #expect(try await stored(id)?.text == "typed", "the note was discarded under its editor")
    #expect(model.detail?.text == "typed")
  }

  /// With nothing typed, the note's row is as empty at the discard's turn as when it was left.
  @Test
  func anEmptyNoteLeftAndSelectedAgainAtOnceIsStillThereThoughNothingIsTyped() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    await model.openNewNote()
    let id = try #require(model.selectedNoteID, "New Note selected nothing")
    await model.settled()
    let release = holdTheActs(of: model)
    model.select(other)
    model.select(id)

    release()
    await model.settled()
    #expect(try await stored(id)?.text == "", "the note was discarded under its editor")
    #expect(model.detail?.text == "")
  }

  /// An empty note, selected, that the server holds too where `isUploaded`.
  private func emptyNote(_ model: AppModel, isUploaded: Bool) async throws -> String {
    let id = try await noted(model, isUploaded ? "typed before" : "")
    guard isUploaded else { return id }
    await model.syncNow()
    try await edit("", into: id, of: model)
    await model.syncNow()
    guard await api.row(id)?.isDeleted == false else { throw DidNot("the note was not uploaded") }
    return id
  }

  /// The discard asked for as the note was left first has its turn once the note is left again, with the text in it.
  @Test(arguments: [false, true])
  func anEmptyNoteLeftAndSelectedAgainThatIsTypedIntoAndLeftKeepsWhatWasTyped(isUploaded: Bool)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await emptyNote(model, isUploaded: isUploaded)
    let release = holdTheActs(of: model)
    model.select(other)
    model.select(id)
    try type("typed", into: id, of: model)
    model.select(other)

    release()
    await model.settled()
    #expect(try await stored(id)?.text == "typed", "the text went with the discarded note")
    #expect(model.notes.contains { $0.text == "typed" })
    await model.syncNow()
    #expect(await api.row(id)?.isDeleted == false)
    #expect(try await stored(id)?.isWaiting == false)
  }

  @Test(arguments: [false, true])
  func anEmptyNoteSelectedAgainAsItsDiscardIsWrittenKeepsWhatIsTyped(isUploaded: Bool) async throws
  {
    defer { keychain.delete() }
    let datesAsked = Mutex(0)
    let model = try await launched(now: {
      datesAsked.withLock { $0 += 1 }
      return millisecondsSince1970()
    })
    let other = try await noted(model, "other")
    let id = try await emptyNote(model, isUploaded: isUploaded)
    let release = try await holdTheWriter()
    let before = datesAsked.withLock { $0 }
    model.select(other)
    // A store's write is dated as it is asked for
    try await waitUntil("the discard's write") { datesAsked.withLock { $0 } > before }
    model.select(id)
    try type("typed", into: id, of: model)

    release()
    await model.settled()
    #expect(try await stored(id)?.text == "typed", "the text went with the discarded note")
    #expect(model.detail == .plain(text: "typed"))
  }

  @Test
  func anEmptyNoteLeftAfterItsUploadBecomesATombstoneTheSyncPushes() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    await model.openNewNote()
    let id = try #require(model.selectedNoteID, "New Note selected nothing")
    try await edit("typed", into: id, of: model)
    await model.syncNow()
    try await edit("", into: id, of: model)
    await model.syncNow()
    let uploaded = try #require(try await stored(id))
    #expect(!uploaded.isWaiting, "the empty note never finished its upload")

    model.select(nil)
    await model.settled()
    #expect(try await tombstoneCount(id) == 1, "the uploaded empty note left no tombstone")
    #expect(model.notes.isEmpty)

    await model.syncNow()
    #expect(try await rowCount(id) == 0, "the tombstone's delete was never pushed")
  }

  @Test
  func aNoteWithTextStaysWhenItIsLeft() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")

    model.select(nil)
    await model.settled()
    #expect(try await stored(id)?.text == "kept")
    #expect(model.notes.map(\.id) == [id])
  }

  @Test
  func theLaunchDiscardsEveryEmptyNote() async throws {
    defer { keychain.delete() }
    let neverUploaded = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: neverUploaded, text: "", now: 1)
    let model = try await launched()
    #expect(try await stored(neverUploaded) == nil, "the launch kept an empty note that was left")
    #expect(
      await api.row(neverUploaded) == nil, "something was sent for a note that was never uploaded")

    let kept = try await noted(model, "kept")
    await model.openNewNote()
    let uploaded = try #require(model.selectedNoteID, "New Note selected nothing")
    try await edit("typed", into: uploaded, of: model)
    await model.syncNow()
    try await edit("", into: uploaded, of: model)
    await model.syncNow()
    let relaunched = try await openModel(keychain: keychain)
    await relaunched.start()
    guard screen(relaunched) == "ready" else {
      throw DidNot("the relaunch ended on \(screen(relaunched))")
    }
    // start returns after the launch's own sync, so the tombstone is already pushed.
    #expect(relaunched.notes.map(\.id) == [kept])
    #expect(try await rowCount(uploaded) == 0, "the launch's tombstone was never pushed")
    #expect(
      await api.row(uploaded)?.isDeleted == true,
      "the launch sent no delete for the uploaded empty note")
  }

  @Test
  func aPasswordSetUpForAUITestIsFoundAsARelaunchFindsIt() async throws {
    let suffix = ".tests." + UUID().uuidString
    // two, as two launches have: each keeps in its own memory a key the Keychain refused
    let earlier = MasterKeychain(tempStoreSuffix: suffix)
    let later = MasterKeychain(tempStoreSuffix: suffix)
    defer { later.delete() }
    try await UITestPasswordSetUp.run(
      password: "pw", storePath: storePath, keychain: earlier, api: line,
      waits: .standard)

    let model = try await openModel(keychain: later)
    await model.start()
    try #require(screen(model) == "ready")
    let id = try await noted(model, "secret")
    model.pressLock()
    #expect(model.lockSheet == LockSheet(noteID: id), "the session holds the password set up")
    await model.submitLockSheet(noteID: id, password: "pw")
    #expect(model.selectedNote?.isLocked == true, "the password set up does not lock a note")
  }

  @Test
  func aPasswordIsNotSetUpForAUITestOverOneThatIsThere() async throws {
    defer { keychain.delete() }
    _ = try await launched()
    let keyring = try await api.keyring().keyring

    let failed = await #expect(throws: UITestPasswordSetUp.Failed.self) {
      try await UITestPasswordSetUp.run(
        password: "another", storePath: storePath, keychain: keychain, api: line,
        waits: .standard)
    }
    #expect(
      failed?.why.description.contains("came to the notes") == true, "\(String(describing: failed))"
    )
    #expect(
      try await api.keyring().keyring == keyring, "the setup replaced the password that was there")
  }

  @Test
  func aPasswordSetUpForAUITestThatFailsSaysWhy() async throws {
    defer { keychain.delete() }
    await line.set(.keyringPutNeverArrives)

    let failed = await #expect(throws: UITestPasswordSetUp.Failed.self) {
      try await UITestPasswordSetUp.run(
        password: "pw", storePath: storePath, keychain: keychain, api: line,
        waits: .standard)
    }
    let said = failed?.why.description ?? ""
    #expect(
      said.contains("the setup ended on the setup screen (the server is out of reach)"), "\(said)")
  }

  @Test
  func newNoteOnTheSetupAndUnlockScreensWritesNothingAndTheMacStartsOnAListedNote() async throws {
    defer { keychain.delete() }
    let setup = try await openModel(keychain: keychain, idiom: .mac)
    await setup.start()
    try #require(screen(setup) == "setup")
    await setup.openNewNote()
    #expect(try await storedRows().isEmpty, "New Note on the setup screen wrote a row")
    await setup.beginSetup(password: "pw")
    #expect(setup.selectedNoteID == nil, "the setup left a selection with no note behind it")
    let kept = try await noted(setup, "kept")

    keychain.delete()
    let model = try await openModel(keychain: keychain, idiom: .mac)
    await model.start()
    try #require(screen(model) == "unlock")
    #expect(!model.isNewNoteEnabled, "New Note is offered on the unlock screen")
    await model.openNewNote()
    #expect(try await storedRows().map(\.id) == [kept], "New Note on the unlock screen wrote a row")
    await model.unlock(with: "pw")
    #expect(
      model.selectedNoteID == kept,
      "the unlock selected \(model.selectedNoteID ?? "no note"), not the listed one")
    #expect(model.isNewNoteEnabled)
  }

  @Test
  func aNewNotePressOnTheEmptyNoteThatIsOpenCreatesNothingAndAsksForTheFocusAgain() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    await model.openNewNote()
    let id = try #require(model.selectedNoteID, "New Note selected nothing")
    let first = try #require(model.focusRequest, "New Note asked for no focus")

    await model.openNewNote()
    #expect(model.selectedNoteID == id)
    let again = try #require(model.focusRequest, "the second press took the focus request")
    #expect(
      again != first,
      "the second press asked nothing the editor showing the note can tell from the first")
    #expect(try await storedRows().count == 1)
  }

  @Test
  func aBlobRefusingTheSessionsPasswordWhileTheKeyringStillOpensSaysTheNoteWasLockedWithAnother()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let sealed = try #require(try await stored(id)?.blob)
    let elsewhere = try NotesCrypto.sealLockedNote(
      "secret", key: NotesCrypto.makeLockedNoteKey(password: "another password 12"))
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))
    _ = try await otherStore().rewrapLockedBlobs([
      BlobChange(id: id, expected: sealed, blob: elsewhere)
    ])

    await model.syncNow()
    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
    #expect(model.detail?.lockedLine?.failure == Message.lockedWithAnotherPassword)
    #expect(
      model.hasVerifiedPassword, "a keyring that still opens under the session's password lost it")
    #expect(!model.isOpen(id))

    model.select(nil)
    await model.settled()
    await derivations.close()
    model.select(id)
    try await waitUntil("the end of the selection") { model.actsLeft == 0 }
    #expect(
      model.detail == .opening(LockedLine(isWorking: true)),
      "selecting it again opened nothing by itself")
    await derivations.open()
  }

  @Test
  func aBlobAndTheKeyringRefusingTheSessionsPasswordSaysItChangedOnAnotherDevice() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let sealed = try #require(try await stored(id)?.blob)
    let elsewhere = try NotesCrypto.sealLockedNote(
      "secret", key: NotesCrypto.makeLockedNoteKey(password: "another password 12"))
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))
    _ = try await otherStore().rewrapLockedBlobs([
      BlobChange(id: id, expected: sealed, blob: elsewhere)
    ])
    let masterKey = try #require(try await keychain.masterKey())
    try await api.replaceKeyring(
      with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))

    await model.syncNow()
    try await waitUntil("the keyring's refusal") {
      model.detail?.lockedLine?.failure == Message.changedElsewhere
    }
    #expect(
      model.detail?.isPrompt == true, "the detail offers no field for the password it asks for")
    #expect(
      !model.hasVerifiedPassword, "the password the keyring refused is still kept for the session")
    #expect(!model.isOpen(id))
  }

  @Test
  func
    aLeftNotesRefusalOfTheSessionPasswordAsksForThePasswordItWasLockedWithAndTheSessionKeepsItsOwn()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)

    model.select(left.id)
    await model.settled()
    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
    #expect(model.detail?.lockedLine?.failure == Message.lockedWithAnotherPassword)
    #expect(
      model.detail?.isPrompt == true, "the detail offers no field for the password it asks for")
    #expect(
      model.hasVerifiedPassword,
      "the note's refusal dropped a password the keyring still opens under")
    #expect(!model.isOpen(left.id))
  }

  @Test
  func aTypoAtALeftNotesPromptIsSaidThereAndThePromptStaysAndTheSessionKeepsItsPassword()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    model.select(left.id)
    await model.settled()
    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }

    await model.openLockedNote(id: left.id, password: "typo")
    #expect(model.detail?.lockedLine?.failure == .wrongPassword)
    #expect(
      model.detail?.isPrompt == true, "a typo turned the detail back to the state with no field")
    #expect(model.hasVerifiedPassword, "a typo dropped the session's password")
  }

  @Test
  func aTypedPasswordThatOpensALeftNoteIsNotAdmittedWhileTheSessionHoldsItsOwn() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    model.select(left.id)
    await model.settled()
    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }

    await model.openLockedNote(id: left.id, password: "another password 12")
    #expect(model.isOpen(left.id))
    #expect(model.isOpen(left.id))

    let plain = try await noted(model, "plain")
    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress == nil }
    #expect(model.lockSheet == nil, "the password that opened one note stood in for the session's")
    let blob = try #require(try await stored(plain)?.blob, "the press sealed nothing")
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "plain")
  }

  @Test
  func aLeftNoteOpenedWithItsPasswordMovesToTheSessionsAndIsNoLongerNamed() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    model.select(left.id)
    await model.settled()
    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }

    await model.openLockedNote(id: left.id, password: "another password 12")
    #expect(model.isOpen(left.id))
    let moved = try #require(try await stored(left.id)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(moved, password: "pw2").text
        == "sealed elsewhere")
    #expect(model.attentionLine == nil, "the left-notes sentence outlived the last left note")
    #expect(model.isOpen(left.id))
    #expect(
      try await stored(left.id)?.updatedAt == left.updatedAt,
      "the move dated the note as edited now")

    try await edit("edited after the move", into: left.id, of: model)
    let edited = try #require(try await stored(left.id)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(edited, password: "pw2").text
        == "edited after the move",
      "the open copy went on sealing under the old password")
  }

  /// The note is locked again as soon as it is shown open: its open moves it to the session's password, and reads the list
  /// after that.
  @Test
  func aLeftNoteLockedAgainWhileItsOpenEndsStaysLockedWithItsUnlock() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    model.select(left.id)
    await model.settled()
    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
    var isPressed = false
    func pressOnceOpen() {
      afterTheNextChange(ofTheRouteOf: model) {
        guard model.isOpen(left.id) else { return pressOnceOpen() }
        model.pressLock()
        isPressed = true
      }
    }
    pressOnceOpen()

    await model.openLockedNote(id: left.id, password: "another password 12")
    try await waitUntil("the press") { isPressed }
    await model.settled()
    #expect(!model.isOpen(left.id))
    #expect(model.detail == .lockedLook(LockedLine()), "the locked note offers no Unlock")
  }

  @Test
  func anOpenStartedBeforeTheSessionEndedLandsNothingInTheNextOne() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "sealed elsewhere")
    let masterKey = try #require(try await keychain.masterKey())
    let sealedElsewhere = try NotesCrypto.sealLockedNote(
      "sealed elsewhere",
      key: NotesCrypto.makeLockedNoteKey(password: "another password 12"))
    try #require(
      try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealedElsewhere }.isSealed)
    model.select(nil)
    await model.settled()
    await model.syncNow()

    // The selection starts the session's own open; its derivation waits while the session ends and the next begins.
    await derivations.close()
    model.select(id)
    try await waitUntil("the open's derivation") { await derivations.heldCount == 1 }
    keychain.delete()
    try await waitUntilEnded("the sync that finds no key") { await model.syncNow() }
    try #require(screen(model) == "unlock")
    await keychain.save(masterKey)
    try await waitUntilEnded("the unlock by the key") { await model.appBecameActive() }
    try #require(screen(model) == "ready")
    model.select(id)
    try await waitUntil("the end of the selection") { model.actsLeft == 0 }
    try #require(
      model.detail == .prompt(LockedLine()),
      "the next session's prompt did not stand before the open ended")

    await derivations.open()
    try await waitUntil("the earlier open's end") { model.besideTheActsLeft == 0 }
    #expect(model.detail == .prompt(LockedLine()), "the earlier session's open landed in this one")
  }

  @Test
  func aNoteOpenedWithThePasswordAnotherDeviceChangedToIsNotMovedToTheSessionsStaleOne()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "sealed elsewhere")
    let masterKey = try #require(try await keychain.masterKey())
    try await api.replaceKeyring(
      with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "pw2"))
    let sealedElsewhere = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    try #require(
      try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealedElsewhere }.isSealed)
    model.select(nil)
    await model.settled()
    await model.syncNow()
    // The staleness read waits, so the session still holds the password the keyring no longer opens under.
    await line.holdNextKeyringRead()
    model.select(id)
    await model.settled()
    try await waitUntil("the staleness read") { await line.heldReadCount == 1 }
    try #require(model.hasVerifiedPassword)

    await model.openLockedNote(id: id, password: "pw2")
    #expect(model.isOpen(id))
    let blob = try #require(try await stored(id)?.blob)
    #expect(blob == sealedElsewhere, "the note was sealed again under the session's stale password")
    #expect(model.isOpen(id))
    #expect(
      model.hasVerifiedPassword, "the typed password, which the record takes, is not the session's")
    await line.releaseHeldRead()
  }

  @Test
  func theAccountsPasswordTypedOfflineAtALeftNoteSaysToConnectAndIsNotCalledIncorrect() async throws
  {
    defer { keychain.delete() }
    let left = try await leftByAChange(try await launched())
    let model = try await relaunched()
    model.select(left.id)
    await model.settled()
    await line.set(.keyringReadsFail)

    await model.openLockedNote(id: left.id, password: "pw2")
    #expect(model.detail?.lockedLine?.failure == .noConnection)
    #expect(!model.hasVerifiedPassword)
  }

  @Test
  func aPasswordChangeKeepsEachLockedNotesEditDate() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let arriving = try await noted(model, "arrives sealed")
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let sealedAt = try #require(try await stored(id)?.updatedAt)
    let sealedElsewhere = try NotesCrypto.sealLockedNote(
      "arrives sealed", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    await line.beforeNextKeyringPut {
      _ = try await otherStore().sealPlainNote(id: arriving, now: 1) { _ in sealedElsewhere }
    }
    await theNextMillisecond()

    #expect(await change(model, current: "pw", new: "pw2"))
    #expect(try await stored(id)?.updatedAt == sealedAt, "the commit dated the note as edited now")
    #expect(try await stored(arriving)?.updatedAt == 1, "the settle dated the note as edited now")
    #expect(try await stored(arriving)?.blob != sealedElsewhere, "the settle moved nothing")
  }

  @Test
  func aKeptCommitLandingDoesNotBringBackAPasswordDroppedSinceTheChange() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    _ = try await noted(model, "plain")
    try await refuseWrites()
    await change(model, current: "pw", new: "pw2")
    try #require(model.hasPendingCommit)
    let masterKey = try #require(try await keychain.masterKey())
    try await api.replaceKeyring(
      with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "pw3"))
    model.pressLock()
    try await waitUntil("the lock sheet") { model.lockSheet != nil }
    try #require(!model.hasVerifiedPassword)
    model.lockSheetDismissed()
    try await allowWrites()

    await model.syncNow()
    #expect(!model.hasPendingCommit, "the kept commit did not land")
    #expect(
      !model.hasVerifiedPassword, "the kept commit brought back the password the keyring refused")
  }

  @Test
  func aTypedPasswordTheKeyringRefusesOpensItsNoteAndIsNotAdopted() async throws {
    defer { keychain.delete() }
    let left = try await leftByAChange(try await launched())
    let model = try await relaunched()
    model.select(left.id)
    await model.settled()
    try #require(model.detail?.lockedLine != nil)

    await model.openLockedNote(id: left.id, password: "another password 12")
    #expect(model.isOpen(left.id))
    #expect(
      !model.hasVerifiedPassword, "a password the keyring refuses was adopted for the session")
    let plain = try await noted(model, "plain")
    model.pressLock()
    #expect(model.lockSheet?.noteID == plain, "the lock did not ask for the password")
    #expect(model.lockSheet?.failure == nil, "the lock opened on a sentence")
  }

  @Test
  func aTypedPasswordThatOpensItsNoteIsAdoptedOnlyOnceTheKeyringTakesIt() async throws {
    defer { keychain.delete() }
    let first = try await launched()
    let id = try await noted(first, "secret")
    try await locked(first, id: id)
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    await line.set(.keyringReadsFail)

    await model.openLockedNote(id: id, password: "pw")
    #expect(model.isOpen(id), "the open needed the server")
    #expect(!model.hasVerifiedPassword, "a password the keyring never checked was adopted")
  }

  @Test
  func theCurrentPasswordTypedAtALeftNoteSaysItWasLockedWithAnotherAndIsAdopted() async throws {
    defer { keychain.delete() }
    let left = try await leftByAChange(try await launched())
    let model = try await relaunched()
    model.select(left.id)
    await model.settled()
    try #require(model.detail?.lockedLine != nil)

    await model.openLockedNote(id: left.id, password: "pw2")
    #expect(model.detail?.lockedLine?.failure == .lockedWithAnotherPassword)
    #expect(model.detail?.isPrompt == true)
    #expect(
      model.hasVerifiedPassword, "the password the keyring takes was not kept for the session")
  }

  @Test(arguments: [LockedNoteKeyring.unreachable, .sayingNothing, .damaged])
  func aLeftNoteAsksForItsPasswordAtOnceWhateverTheKeyringReadSaysAndOpensWithIt(
    keyring: LockedNoteKeyring
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    switch keyring {
    case .unreachable:
      await line.set(.keyringReadsFail)
    case .sayingNothing:
      await line.set(.keyringReadsAnswer500)
    case .damaged:
      try await api.replaceKeyring(with: Data("AAAA".utf8))
    }

    model.select(left.id)
    await model.settled()
    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
    #expect(model.detail?.lockedLine?.failure == Message.lockedWithAnotherPassword)
    #expect(
      model.detail?.isPrompt == true, "the detail offers no field for the password it asks for")
    #expect(
      model.hasVerifiedPassword,
      "a keyring read that refused nothing dropped the session's password")
    await model.openLockedNote(id: left.id, password: "another password 12")
    #expect(model.isOpen(left.id))
    #expect(model.isOpen(left.id))
  }

  @Test
  func aKeyringRefusingTheSessionsPasswordSaysItChangedOnAnotherDevice() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    let masterKey = try #require(try await keychain.masterKey())
    try await api.replaceKeyring(
      with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))

    model.pressLock()
    try await waitUntil("the lock sheet") { model.lockSheet != nil }
    #expect(model.lockSheet?.failure == Message.changedElsewhere)
    #expect(model.lockPress == nil, "the refusal was said where no field is")
    #expect(
      !model.hasVerifiedPassword, "the password the record refused is still kept for the session")
    #expect(try await stored(id)?.isLocked == false, "a refused password sealed the note")

    await model.submitLockSheet(noteID: id, password: "pw")
    #expect(model.lockSheet?.failure == Message.wrongPassword)
  }

  @Test
  func aLockPressWithNoVerifiedPasswordOpensTheSheetAndItsSealAdmitsTheTypedPassword() async throws
  {
    defer { keychain.delete() }
    let id = try await noted(try await launched(), "secret")
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    try #require(!model.hasVerifiedPassword)

    model.pressLock()
    #expect(model.lockSheet == LockSheet(noteID: id))
    #expect(model.lockPress == nil, "a press with no password to seal with started a seal")

    await model.submitLockSheet(noteID: id, password: "pw")
    #expect(model.lockSheet == nil, "the sheet stayed up over the note it sealed")
    #expect(try await stored(id)?.isLocked == true)
    #expect(model.detail == .lockedLook(LockedLine()))
    #expect(
      model.hasVerifiedPassword, "the password the keyring verified was not kept for the session")
  }

  @Test
  func theRowsAndTheLeftNotesSentenceDateANoteByTheModelsClockLocaleAndCalendar() async throws {
    defer { keychain.delete() }
    let edited = 1_700_000_000_000
    let clock = OSAllocatedUnfairLock(initialState: edited)
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = .gmt
    let model = AppModel(
      api: line, store: try await openStore(at: storePath), keychain: keychain,
      idiom: .phone,
      now: { clock.withLock { $0 } }, locale: Locale(identifier: "de_DE"), calendar: utc)
    await model.start()
    await model.beginSetup(password: "pw")
    try #require(screen(model) == "ready")
    let id = try await noted(model, "Plans")
    let note = try #require(model.notes.first { $0.id == id })
    // Edited 2023-11-14 22:13 UTC, read 26 hours later: two calendar days back in UTC, one east of it (the
    // simulator's Taipei among them), so the device's own calendar would say "gestern".
    clock.withLock { $0 = edited + 26 * 3_600_000 }

    #expect(model.rowLines(of: note).date == "vorgestern")
    #expect(
      model.message(of: LeftNotes(ofAKnownForm: [note.updatedAt])).text
        == "Notes changed the password. One locked note still has the password it was locked with: the one "
        + "last edited vorgestern. To move it to the new password, open it with that password.")
  }

  @Test
  func aLockSheetSubmitNamingAnotherNoteSealsNothing() async throws {
    defer { keychain.delete() }
    let first = try await launched()
    let other = try await noted(first, "other")
    let id = try await noted(first, "secret")
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    model.pressLock()
    try #require(model.lockSheet == LockSheet(noteID: id))

    await model.submitLockSheet(noteID: other, password: "pw")
    #expect(model.lockSheet == LockSheet(noteID: id), "a submit for another note took the sheet")
    #expect(try await stored(other)?.isLocked == false, "a submit for another note sealed it")
  }

  @Test
  func aSheetThatRefusedATypoTakesTheNextSubmit() async throws {
    defer { keychain.delete() }
    let id = try await noted(try await launched(), "secret")
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    model.pressLock()

    await model.submitLockSheet(noteID: id, password: "typo")
    #expect(model.lockSheet == LockSheet(noteID: id, isWorking: false, failure: .wrongPassword))
    #expect(try await stored(id)?.isLocked == false, "a typo sealed the note")

    await model.submitLockSheet(noteID: id, password: "pw")
    #expect(model.lockSheet == nil, "the sheet did not take the submit after a typo")
    #expect(try await stored(id)?.isLocked == true)
  }

  @Test
  func aCancelledLockSheetClosesAndTheNextPressOpensItWithNoSentence() async throws {
    defer { keychain.delete() }
    let id = try await noted(try await launched(), "secret")
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    model.pressLock()
    await model.submitLockSheet(noteID: id, password: "typo")
    try #require(
      model.lockSheet?.failure == .wrongPassword, "the sheet was dismissed with no sentence to keep"
    )

    model.lockSheetDismissed()
    #expect(model.lockSheet == nil, "a dismissed sheet was left to present again")

    model.pressLock()
    #expect(
      model.lockSheet == LockSheet(noteID: id),
      "the next press opened the sheet with an old sentence")
  }

  @Test
  func aSealThatEndsAfterTheSelectionMovedStandsNoDetailUp() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")

    model.pressLock()
    model.select(nil)
    await model.settled()
    try await waitUntil("the press's end") { model.lockPress == nil }
    #expect(try await stored(id)?.isLocked == true)
    #expect(model.detail == nil, "a detail stands for a note that is not the selection")
  }

  @Test
  func aSessionPasswordRefusedAfterTheSelectionMovedIsSaidOnThePressAndOpensNoSheet() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    let masterKey = try #require(try await keychain.masterKey())
    try await api.replaceKeyring(
      with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))

    model.pressLock()
    model.select(nil)
    await model.settled()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(model.lockPress == LockPress(noteID: id, isWorking: false, failure: .changedElsewhere))
    #expect(model.lockSheet == nil, "a sheet opened over a note that is not on screen")
  }

  @Test
  func aLockPressAgainstADamagedKeyringSaysSoOnThePressAndKeepsThePassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await api.replaceKeyring(with: Data("AAAA".utf8))

    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(model.lockPress == LockPress(noteID: id, isWorking: false, failure: .keyringUnusable))
    #expect(try await stored(id)?.isLocked == false, "a lock no keyring verified sealed the note")
    #expect(
      model.hasVerifiedPassword, "a keyring that does not parse dropped a password it never checked"
    )
  }

  @Test
  func aLockPressWithTheServerOutOfReachSaysToConnectAndKeepsThePassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    await line.set(.keyringReadsFail)

    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(
      model.lockPress == LockPress(noteID: id, isWorking: false, failure: .noConnectionToLock))
    #expect(try await stored(id)?.isLocked == false, "a lock no keyring verified sealed the note")
    #expect(model.hasVerifiedPassword, "a lost connection dropped a password nothing refused")
  }

  @Test
  func aLockPressRefusalLineEndsWhenTheSelectionLeavesItsNote() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    await line.set(.keyringReadsFail)

    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(model.lockPress?.failure == .noConnectionToLock)

    model.select(nil)
    await model.settled()
    #expect(model.lockPress == nil, "the refusal line stands on for a note that is not selected")
    model.select(id)
    await model.settled()
    #expect(model.lockPress == nil, "the refusal line stood again on the note it was left with")
    #expect(model.isLockNoteEnabled)
  }

  @Test
  func aRefusedCreateDeleteAndUndoSentenceStandsThroughASelectionChange() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let one = try await noted(model, "one")
    let two = try await noted(model, "two")
    try await refuseWrites()

    await model.openNewNote()
    #expect(model.storeFailures.last == .create)
    model.select(one)
    await model.settled()
    #expect(
      model.attentionLine == .storeFailure(Message.couldNotCreate),
      "a selection change ended a refused create's sentence")

    await delete(try #require(model.notes.first { $0.id == two }), of: model)
    #expect(model.storeFailures.last == .delete)
    model.select(two)
    await model.settled()
    #expect(
      model.attentionLine == .storeFailure(Message.couldNotDelete),
      "a selection change ended a refused delete's sentence")

    try await allowWrites()
    model.select(one)
    await model.settled()
    await delete(try #require(model.notes.first { $0.id == two }), of: model)
    try await refuseWrites()
    model.undoDelete()
    await model.settled()
    #expect(model.undoOffer?.isRefused == true)
    model.select(nil)
    await model.settled()
    #expect(model.undoOffer != nil)
    #expect(
      model.attentionLine == .storeFailure(Message.couldNotUndo),
      "a selection change ended a refused undo's sentence")
  }

  @Test
  func aRefusedReadsSentenceStandsThroughASelectionChange() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")
    model.select(nil)
    await model.settled()
    try await exec("DROP TABLE notes")
    await line.set(.keyringReadsFail)
    await model.syncNow()
    #expect(model.attentionLine == .storeFailure(Message.couldNotRead))

    // Leaving a note asks the broken store to discard it, which has the delete's own sentence: only a selection that lands is tried.
    model.select(id)
    await model.settled()
    #expect(
      model.noteStoreFailure == Message.couldNotRead,
      "a selection change ended a refused read's sentence")
  }

  @Test
  func aRefusedCreateSentenceEndsWithTheNextCreateThatLands() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    try await refuseWrites()
    await model.openNewNote()
    #expect(model.storeFailures.last == .create)

    try await allowWrites()
    await model.openNewNote()
    #expect(model.selectedNoteID != nil, "the create did not land")
    #expect(
      model.storeFailures.isEmpty, "a create that landed left the refused one's sentence standing")
  }

  @Test
  func aRefusedReadSentenceEndsWithTheNextReadThatLands() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "kept")
    model.select(nil)
    await model.settled()
    try await exec("ALTER TABLE notes RENAME TO aside")
    await line.set(.keyringReadsFail)
    await model.syncNow()
    #expect(model.storeFailures.last == .read)

    try await exec("ALTER TABLE aside RENAME TO notes")
    await model.syncNow()
    #expect(
      model.storeFailures.isEmpty, "a read that landed left the refused one's sentence standing")
    #expect(model.notes.map(\.text) == ["kept"])
  }

  @Test
  func aRefusedDeletesSentenceStandsThroughAReadThatIsRefusedAndTheOneThatLandsAfterIt()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")
    try await refuseWrites()
    await delete(try #require(model.notes.first { $0.id == id }), of: model)
    try #require(model.attentionLine == .storeFailure(.couldNotDelete))
    await line.set(.keyringReadsFail)

    try await exec("ALTER TABLE notes RENAME TO aside")
    await model.syncNow()
    #expect(model.noteStoreFailure == .couldNotRead)
    #expect(model.attentionLine == .storeFailure(.couldNotDelete), "the read took its place")
    try await exec("ALTER TABLE aside RENAME TO notes")
    await model.syncNow()
    #expect(model.noteStoreFailure == nil)
    #expect(model.attentionLine == .storeFailure(.couldNotDelete), "a read ended a delete's")

    try await allowWrites()
    try await deleteInTheStore(id)
    await delete(try #require(model.notes.first { $0.id == id }), of: model)
    #expect(model.attentionLine == nil, "the note is gone and the line says it was not deleted")
  }

  /// The first read is held as it is issued, and the edit's read lands meanwhile.
  @Test
  func aRefusedReadOfTheListThatALaterOneOvertookSaysNothing() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")
    await line.set(.keyringReadsFail)
    let log = SystemLog(of: "store")
    await listReads.close()
    let first = Task { await model.syncNow() }
    try await waitUntil("the first read") { await listReads.heldCount == 1 }
    await listReads.letTheNextOnesPass()
    try type("kept, typed on", into: id, of: model)
    try await waitUntil("the later read") { model.notes.map(\.text) == ["kept, typed on"] }
    await model.settled()
    try #require(await listReads.heldCount == 1, "the first read ended before the later one")

    // The store's error names the column, by which the line is told from another test's
    let missing = "missing_" + UUID().uuidString.replacing("-", with: "")
    try await exec(
      "ALTER TABLE notes RENAME TO aside",
      """
      CREATE VIEW notes AS SELECT id, text, blob, base, deleted, waiting, sent, typed_copy, revision,
        \(missing) AS edited_at FROM aside
      """)
    await listReads.open()
    await first.value
    _ = try await log.lines(with: "the first read's refusal") {
      $0.contains("the store refused the read") && $0.contains(missing)
    }
    #expect(model.noteStoreFailure == nil, "a list that is current is said not to have loaded")
    #expect(model.storeFailures == [])
  }

  @Test
  func theSyncsAStoreRefusalsAndARefusedChangesSentenceEndWithTheSession() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "one")
    model.openChangeForm()
    try await refuseWrites()
    model.select(nil)
    await model.settled()
    await model.openNewNote()
    #expect(model.attentionLine == .storeFailure(Message.couldNotCreate))
    #expect(await change(model, current: "typo", new: "pw2") == false)
    #expect(model.changeForm?.failure == Message.wrongPassword)
    model.select(id)
    await model.settled()
    await line.set(.keyringReadsFail)
    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(model.lockPress?.failure == .noConnectionToLock)
    await line.set(.keyringReadsAnswer500)
    await model.syncNow()
    guard case .retrying(let sentence) = model.status else {
      throw DidNot(
        "a keyring read the server refused did not leave the sync retrying: \(model.status)")
    }
    #expect(model.attentionLine == .sync(sentence, needsAction: false))

    try await allowWrites()
    keychain.delete()
    await line.set(.none)
    await model.syncNow()
    try await waitUntil("the unlock screen") { screen(model) == "unlock" }
    #expect(
      model.attentionLine == nil, "a sentence of the ended session stands in the attention line")
    #expect(model.lockPress == nil, "a refused press's line outlived its session")
    #expect(model.storeFailures.isEmpty, "a store refusal outlived its session")
    #expect(model.changeForm?.failure == nil, "a refused change's sentence outlived its session")

    await model.unlock(with: "pw")
    #expect(screen(model) == "ready")
    #expect(model.attentionLine == nil)
    #expect(model.changeForm?.failure == nil)
    #expect(model.status == .idle)
  }

  @Test
  func aRefusedUndosSentenceEndsWhenItsOfferEnds() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "one")
    await delete(try #require(model.selectedNote), of: model)
    try await refuseWrites()
    model.undoDelete()
    await model.settled()
    #expect(model.attentionLine == .storeFailure(Message.couldNotUndo))

    try await allowWrites()
    let two = try await noted(model, "two")
    await delete(try #require(model.selectedNote), of: model)
    #expect(model.undoOffer?.note.id == two)
    #expect(model.storeFailures.isEmpty, "the refused undo's sentence outlived its offer")
    #expect(model.attentionLine == .undoOffer)
  }

  @Test
  func aFailedChangeStandsNoSentenceAtTheFormsNextOpening() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    model.openChangeForm()
    #expect(await change(model, current: "typo", new: "pw2") == false)
    #expect(model.changeForm?.failure == Message.wrongPassword)

    model.closeChangeForm()
    model.openChangeForm()
    #expect(model.changeForm?.failure == nil, "the form opened on the last attempt's sentence")
  }

  /// The Mac's window can be closed while its change runs.
  @Test
  func aChangeThatFailsOnceItsFormIsClosedSaysSoBelowTheListAndNotAtTheFormsNextOpening()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")
    await line.set(.keyringPutNeverArrives)
    let (formOpen, formClosed) = AsyncStream.makeStream(of: Void.self)
    await line.beforeNextKeyringPut { for await _ in formOpen {} }
    model.openChangeForm()
    let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change's start") { (model.changeForm?.isWorking == true) }
    model.closeChangeForm()
    formClosed.finish()
    await attempt.value
    #expect(model.changeForm?.failure == nil, "a failure landed for a form that was gone")
    #expect(model.attentionLine == .changeFailed(.noConnection), "the change failed unsaid")

    model.select(nil)
    try #require(id != model.selectedNoteID)
    #expect(model.changeForm?.unseenEnd == nil, "the sentence outlived the next selection")
    model.openChangeForm()
    #expect(model.changeForm?.failure == nil, "a failure stood at the form's next opening")
  }

  /// A change that ends with its form gone, as the Mac's window can be closed while it runs. It is held at its first read
  /// of the keyring until then.
  private func changeUnseen(_ model: AppModel, current: Password, new: Password) async throws {
    await line.holdNextKeyringRead()
    model.openChangeForm()
    let attempt = Task { await model.changePassword(current: current, new: new) }
    try await waitUntil("the change at its read") { await line.heldReadCount > 0 }
    model.closeChangeForm()
    await line.releaseHeldRead()
    await attempt.value
  }

  enum PressAfterAnUnseenChange: CaseIterable {
    case delete
    case undo
    case newNote
  }

  @Test(arguments: PressAfterAnUnseenChange.allCases)
  func thePressAfterAChangeThatFailedUnseenEndsItsSentenceAndIsAnsweredInItsPlace(
    _ press: PressAfterAnUnseenChange
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")
    if press == .undo { await delete(try #require(model.selectedNote), of: model) }
    try await changeUnseen(model, current: "typo", new: "pw2")
    #expect(model.attentionLine == .changeFailed(.wrongPassword))

    try await refuseWrites()
    let refused: Message
    switch press {
    case .delete:
      await delete(try #require(model.notes.first { $0.id == id }), of: model)
      refused = .couldNotDelete
    case .undo:
      model.undoDelete()
      await model.settled()
      refused = .couldNotUndo
    case .newNote:
      await model.openNewNote()
      refused = .couldNotCreate
    }
    #expect(model.attentionLine == .storeFailure(refused), "the press is answered unsaid")
  }

  @Test
  func aKeyTypedAfterAChangeThatFailedUnseenLeavesItsSentence() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")
    try await changeUnseen(model, current: "typo", new: "pw2")
    try await edit("kept, typed on", into: id, of: model)
    #expect(model.attentionLine == .changeFailed(.wrongPassword))
  }

  /// The change before it moved the server's password and not this device's notes, and this one found the store refusing
  /// them still.
  @Test
  func theSentenceOfAnUnseenChangeOverNotesThatWaitToBeMovedEndsAsASyncMovesThem() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    try await refuseWrites()
    await change(model, current: "pw", new: "pw2")
    try #require(model.hasPendingCommit)
    model.openChangeForm()
    let release = holdTheActs(of: model)
    let attempt = Task { await model.changePassword(current: "pw2", new: "pw3") }
    try await waitUntil("the change's start") { model.changeForm?.isWorking == true }
    model.closeChangeForm()
    release()
    await attempt.value
    #expect(model.attentionLine == .changeFailed(.changeNotFinished))

    try await allowWrites()
    await model.syncNow()
    try #require(!model.hasPendingCommit)
    let blob = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
    #expect(model.attentionLine == nil, "the notes are moved and the line says that they are not")
  }

  /// The server's line has the button for it, and stands as long as the server is so.
  @Test(arguments: [false, true])
  func aChangeThatFailedUnseenOnAServerWithoutTheNotesIsSaidBehindTheServersOwnLine(isUsed: Bool)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "kept")
    await model.syncNow()
    let own = await api.copy()
    try await api.empty()
    try await changeUnseen(model, current: "pw", new: "pw2")
    try await waitUntil("the sync the change's end began") {
      model.attentionLine == .serverWithoutTheNotesAndChangeFailed(.serverWithoutTheNotes)
    }

    if isUsed {
      model.askToUseThisServer()
      model.continueToUseThisServer(.noKeyring)
      await model.useThisServer(password: "new")
      #expect(model.attentionLine == nil, "the change was of the other server's password")
    } else {
      try await api.restore(own)
      await model.syncNow()
      #expect(model.attentionLine == .changeFailed(.serverWithoutTheNotes))
    }
  }

  @Test
  func aChangeThatFinishesOnceItsFormIsClosedSaysSoBelowTheListUntilTheFormOpensAgain()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    await line.holdNextKeyringPut()
    model.openChangeForm()
    let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    model.closeChangeForm()
    #expect(model.attentionLine == nil, "the change is said to have ended while it runs")
    await line.releaseHeldPut()
    await attempt.value
    #expect(model.attentionLine == .passwordChanged)

    model.openChangeForm()
    #expect(model.attentionLine == nil)
    await model.changePassword(current: "pw2", new: "pw3")
    #expect(model.changeForm?.isShown == false)
    #expect(model.attentionLine == nil, "the form's closing said it already")
  }

  @Test
  func aRefusedWriteToAnOpenCopyKeepsTheTypingAndSaysSo() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))
    let sealed = try #require(try await stored(id)?.blob)
    try await refuseWrites()

    try await edit("typed more", into: id, of: model)
    #expect(model.isOpen(id), "a refused write closed the copy")
    _ = try #require(model.selectedNote)
    #expect(model.detail?.text == "typed more", "a refused write dropped the typing")
    #expect(model.noteStoreFailure == Message.couldNotEdit, "a refused write said nothing")
    #expect(try await stored(id)?.blob == sealed)

    try await allowWrites()
    try await edit("typed more!", into: id, of: model)
    #expect(model.noteStoreFailure == nil)
    #expect(model.detail?.text == "typed more!")
    let written = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(written, password: "pw").text == "typed more!")
  }

  @Test
  func aKeystrokeOverACopyWhoseRowMovedKeepsBothTextsAndEndsARefusedEditsSentence() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    try await refuseWrites()
    try await edit("typed more", into: id, of: model)
    try #require(model.noteStoreFailure == .couldNotEdit)
    try await allowWrites()
    _ = try await replaceTheRow(of: id, with: "from elsewhere")

    try await edit("typed more!", into: id, of: model)
    #expect(model.noteStoreFailure == nil, "the text is saved and the sentence says it is not")
    #expect(model.detail == .copy(text: "typed more!"))
    #expect(try await sealedText(id) == "typed more!")
    #expect(try await lockedCopyTexts() == ["from elsewhere"])
  }

  @Test
  func aCopyIsBornOnlyWithTheBlobTheStoreHoldsAfterItsDerivation() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: id, text: "secret", now: 1)
    let before = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in before }.isSealed)
    await model.syncNow()
    try #require(model.notes.map(\.id) == [id])

    let moved = try NotesCrypto.sealLockedNote(
      "moved meanwhile", key: NotesCrypto.makeLockedNoteKey(password: "pw"))

    await derivations.close()
    model.select(id)
    try await waitUntil("the open's derivation") { await derivations.heldCount == 1 }
    try #require(
      try await otherStore().rewrapLockedBlobs([BlobChange(id: id, expected: before, blob: moved)])
        .map(\.id) == [id])

    await derivations.open()
    try await waitUntil("the open of the moved row") { model.isOpen(id) }
    #expect(model.detail?.lockedLine == nil)
    _ = try #require(model.selectedNote)
    #expect(
      model.detail?.text == "moved meanwhile",
      "the copy was born with the blob read before the derivation")
  }

  /// Holds the store's writer from another connection until the answered act is called. A write of the app waits for it,
  /// ten seconds at most.
  private func holdTheWriter() async throws -> () -> Void {
    let holder = try SQLiteDatabase(path: storePath.path, file: .mustExist)
    let (begins, begin) = AsyncStream.makeStream(of: Void.self)
    let end = DispatchSemaphore(value: 0)
    let held = Task {
      try await holder.write { _ in
        begin.yield()
        end.wait()
      }
    }
    try TemporaryFolder.ofThisTest().atTheTestsEnd {
      end.signal()
      _ = await held.result
      await holder.close()
    }
    for await _ in begins { break }
    return { end.signal() }
  }

  /// Reads the store's file from another connection until the answered act is called, which returns once the read has ended.
  /// A clear of the texts that left the store waits for it.
  private func holdTheClears() async throws -> () async throws -> Void {
    let reader = try SQLiteDatabase(path: storePath.path, file: .mustExist)
    let (begins, begin) = AsyncStream.makeStream(of: Void.self)
    let end = DispatchSemaphore(value: 0)
    let held = Task {
      defer { begin.finish() }
      try await reader.read { tx in
        let _: Int? = try tx.value("SELECT count(*) FROM notes")
        begin.yield()
        end.wait()
      }
    }
    try TemporaryFolder.ofThisTest().atTheTestsEnd {
      end.signal()
      _ = await held.result
      await reader.close()
    }
    for await _ in begins { break }
    return {
      end.signal()
      try await held.value
    }
  }

  @Test
  func theEditorKeepsTheLaterTypingWhileAnEarlierEditsReadOfTheListLands() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "")
    let releaseTheFirst = holdTheActs(of: model)
    try type("typed", into: id, of: model)
    let releaseTheSecond = holdTheActs(of: model)
    try type("typed more", into: id, of: model)
    releaseTheFirst()
    try await waitUntil("the first edit in the list") { model.notes.map(\.text) == ["typed"] }
    #expect(
      model.detail?.text == "typed more", "the editor followed the first edit's read of the list")

    releaseTheSecond()
    await model.settled()
    #expect(try await stored(id)?.text == "typed more")
    #expect(model.detail?.text == "typed more")
  }

  /// Two devices that hold one note "A", the first with it open, and "A, phone" on the server from the second, with a
  /// row behind it: a pull of one row a page writes the edit and then waits for the row.
  private func noteEditedOnAnotherDevice(_ model: AppModel) async throws -> (
    id: String, phone: AppModel, phoneKeychain: MasterKeychain
  ) {
    let id = try await noted(model, "A")
    await model.syncNow()
    let phone = try await device("phone")
    await phone.model.start()
    await phone.model.unlock(with: "pw")
    phone.model.select(id)
    await phone.model.settled()
    try type("A, phone", into: id, of: phone.model)
    await phone.model.settled()
    await phone.model.syncNow()
    _ = try await noted(phone.model, "the row behind it")
    await phone.model.syncNow()
    try #require(await api.row(id)?.saveNumber == 2, "the phone's edit never reached the server")
    await api.setChangesPageSize(1)
    return (id, phone.model, phone.keychain)
  }

  /// The texts of the conflict copies `model` lists, each without its first line.
  private func copiedTexts(_ model: AppModel) -> [String] {
    model.notes.compactMap(\.text).filter { $0.hasPrefix("Conflicted copy of “") }.compactMap {
      $0.split(separator: "\n\n", maxSplits: 1).last.map(String.init)
    }
  }

  @Test
  func aKeyTypedOverATextThePullHasReplacedKeepsBothTextsOnBothDevices() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let (id, phone, phoneKeychain) = try await noteEditedOnAnotherDevice(model)
    defer { phoneKeychain.delete() }
    await line.holdChangesRead(after: 1)
    let sync = Task { await model.syncNow() }
    try await waitUntil("the pull at its second page") { await line.heldChangesCount == 1 }
    try #require(try await stored(id)?.text == "A, phone", "the first page is not written")
    try #require(model.detail?.text == "A", "the editor shows the pulled text already")

    try type("Ax", into: id, of: model)
    await model.settled()
    await line.releaseHeldChanges()
    await sync.value
    await model.syncNow()
    await phone.syncNow()

    #expect(model.notes.first { $0.id == id }?.text == "Ax", "the note lost what was typed")
    #expect(copiedTexts(model) == ["A, phone"], "the other device's edit is gone here")
    #expect(phone.notes.first { $0.id == id }?.text == "Ax")
    #expect(copiedTexts(phone) == ["A, phone"], "the other device's edit is gone there")
    #expect(model.noteStoreFailure == nil)
    #expect(model.attentionLine == nil, "the copy is said on the screen")
  }

  /// Keeps `model`'s chain of acts waiting until what this returns is called.
  /// `begun` runs once they are held: the acts before have ended by then, and are no longer among those left.
  private func holdTheActs(of model: AppModel, _ begun: @escaping @MainActor () -> Void = {})
    -> () -> Void
  {
    let (held, goesOn) = AsyncStream.makeStream(of: Void.self)
    model.act {
      begun()
      for await _ in held {}
    }
    return { goesOn.finish() }
  }

  /// The pull has written the phone's text, and the screen shows the one before it until the sync has ended.
  @Test
  func aDeleteOfANoteWhoseNewTextTheScreenHasNotShownLeavesItShowsTheTextAndSaysSo() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let (id, _, phoneKeychain) = try await noteEditedOnAnotherDevice(model)
    defer { phoneKeychain.delete() }
    await line.holdChangesRead(after: 1)
    let sync = Task { await model.syncNow() }
    try await waitUntil("the pull at its second page") { await line.heldChangesCount == 1 }
    try #require(try await stored(id)?.text == "A, phone", "the first page is not written")
    try #require(model.detail?.text == "A", "the editor shows the pulled text already")

    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    #expect(try await stored(id)?.text == "A, phone", "the delete took a text never shown")
    #expect(model.detail?.text == "A, phone", "the screen does not show the text that stays")
    #expect(model.undoOffer == nil)
    #expect(model.attentionLine == .changedBeforeDelete)

    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    #expect(try await stored(id) == nil, "the second delete left the note")
    #expect(model.attentionLine == .undoOffer)
    await line.releaseHeldChanges()
    await sync.value
  }

  enum TypedHere: CaseIterable {
    case waiting
    case refused
  }

  @Test(arguments: TypedHere.allCases)
  func aDeleteTakesWhatWasTypedHereAndIsNotWrittenYet(typed: TypedHere) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    switch typed {
    case .waiting:
      let release = holdTheActs(of: model)
      try type("Ab", into: id, of: model)
      model.pressDelete(try #require(model.selectedNote))
      release()
    case .refused:
      try await refuseWrites()
      try await edit("Ab", into: id, of: model)
      try await allowWrites()
      model.pressDelete(try #require(model.selectedNote))
    }
    await model.settled()
    #expect(try await stored(id) == nil, "this device's own typing kept the note")
    #expect(model.attentionLine == .undoOffer)
  }

  @Test
  func aRefusedEditGivesWayToTheTextOfTheNoteThatItsDeleteLeft() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    try await refuseWrites()
    try await edit("Ab", into: id, of: model)
    try await allowWrites()
    try await editInTheStore(id, from: "A", to: "A, phone")

    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    #expect(model.attentionLine == .changedBeforeDelete)
    #expect(model.detail?.text == "A, phone", "the screen does not show the text that stays")
    #expect(model.noteStoreFailure == nil)
    #expect(try await stored(id)?.text == "A, phone")
  }

  /// The note is typed on over a text that the pull has written and the screen has not shown: the delete takes what was
  /// typed, and the other device's text stays in its copy.
  @Test
  func aDeleteOfWhatWasTypedOverATextNotShownTakesTheTypedTextAlone() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let (id, _, phoneKeychain) = try await noteEditedOnAnotherDevice(model)
    defer { phoneKeychain.delete() }
    await line.holdChangesRead(after: 1)
    let sync = Task { await model.syncNow() }
    try await waitUntil("the pull at its second page") { await line.heldChangesCount == 1 }
    try #require(try await stored(id)?.text == "A, phone", "the first page is not written")

    try type("Ab", into: id, of: model)
    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    #expect(try await stored(id) == nil, "this device's own typing kept the note")
    #expect(copiedTexts(model) == ["A, phone"], "the text that was never shown is gone")
    #expect(model.attentionLine == .undoOffer)
    await line.releaseHeldChanges()
    await sync.value
  }

  enum OwnSeal: CaseIterable {
    case lock
    case passwordChange
  }

  /// The delete is pressed while the write of the seal waits for its turn.
  @Test(arguments: OwnSeal.allCases)
  func aDeleteBehindThisDevicesOwnSealOfTheNoteDeletesIt(seal: OwnSeal) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    if seal == .passwordChange {
      try await locked(model, id: id)
      model.select(nil)
      await model.settled()
    }
    await line.holdNextKeyringPutAnswer()
    let change =
      seal == .passwordChange ? Task { await change(model, current: "pw", new: "pw2") } : nil
    if change != nil {
      try await waitUntil("the PUT of the change") { await line.heldPutCount == 1 }
    }
    let release = holdTheActs(of: model)
    if change != nil { await line.releaseHeldPut() } else { model.pressLock() }
    try await waitUntil("the write of the seal in the acts") { model.actsLeft == 2 }

    model.pressDelete(try #require(model.notes.first { $0.id == id }))
    release()
    await model.settled()
    #expect(try await stored(id) == nil, "this device's own seal kept the note")
    #expect(model.attentionLine != .changedBeforeDelete)
    _ = await change?.value
  }

  /// Another device sealed the note anew, and the screen has not shown it. What the session's password opens to the text
  /// that was shown last, of the open copy or of the one that this device's Lock closed, is the same note.
  @Test(arguments: [
    (true, "secret", "pw", true), (true, "secret, phone", "pw", false),
    (true, "secret", "pw2", false), (false, "secret", "pw", true),
    (false, "secret, phone", "pw", false), (false, "secret", "pw2", false),
  ])
  func aDeleteOfALockedNoteSealedAnewElsewhereLooksAtTheTextThatWasShown(
    isOpen: Bool, text: String, password: Password, isDeleted: Bool
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    if !isOpen {
      model.pressLock()
      await model.settled()
      try #require(!model.isOpen(id))
    }
    _ = try await replaceTheRow(of: id, with: text, under: password)

    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    #expect(try await stored(id) == nil ? isDeleted : !isDeleted)
    #expect(model.attentionLine == (isDeleted ? .undoOffer : .changedBeforeDelete))
    guard !isDeleted else { return }
    if isOpen, password == "pw" {
      try await waitUntil("the text that stays on the screen") { model.detail?.text == text }
    }
    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    #expect(try await stored(id) == nil, "the second delete left the note")
  }

  /// "é" as one character, and as an "e" with an accent after it: a password that a note keeps in the one form is not the
  /// one it keeps in the other.
  @Test
  func aDeleteOfALockedNoteSealedAnewElsewhereWithItsTextInOtherBytesLeavesItOnce() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "caf\u{E9}")
    let elsewhere = try await replaceTheRow(of: id, with: "cafe\u{301}")

    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    #expect(try await stored(id)?.blob == elsewhere, "the delete took a text never shown")
    #expect(model.attentionLine == .changedBeforeDelete)
  }

  /// The refused edit stands in the place of the other device's text, which the note was opened again with. It goes as the
  /// note is left, and the text has been on no screen all the same.
  @Test(arguments: [false, true])
  func aDeleteOfALockedNoteOpenedAgainUnderARefusedEditLeavesItsNewText(isLeft: Bool) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "another note")
    let id = try await openLocked(model, "secret")
    try await refuseWrites()
    try await edit("secret, typed on", into: id, of: model)
    try await allowWrites()
    let elsewhere = try await replaceTheRow(of: id, with: "secret, phone")
    await model.syncNow()
    try await waitUntil("the note open again") {
      await model.settled()
      return model.isOpen(id) && model.selectedNote?.blob == elsewhere
    }
    try #require(model.detail?.text == "secret, typed on")
    if isLeft {
      model.select(other)
      await model.settled()
      try #require(model.isOpen(id))
    }

    model.pressDelete(try #require(model.notes.first { $0.id == id }))
    await model.settled()
    #expect(try await stored(id)?.blob == elsewhere, "the delete took a text never shown")
    #expect(model.attentionLine == .changedBeforeDelete)
    if !isLeft {
      try await waitUntil("the text that stays on the screen") {
        model.detail?.text == "secret, phone"
      }
    }
    model.pressDelete(try #require(model.notes.first { $0.id == id }))
    await model.settled()
    #expect(try await stored(id) == nil, "the second delete left the note")
  }

  /// The Lock press closes the open copy between the delete's press and its turn.
  @Test
  func aDeleteBehindTheCloseOfItsNotesOpenCopyLooksAtTheTextThatWasOpen() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    _ = try await replaceTheRow(of: id, with: "secret")
    let release = holdTheActs(of: model)
    model.pressLock()
    model.pressDelete(try #require(model.selectedNote))
    release()
    await model.settled()
    #expect(try await stored(id) == nil, "a lock of the text on the screen kept the note")
    #expect(model.attentionLine == .undoOffer)
  }

  /// The press seals the text that the pull has written, and the locked note's look does not show it either.
  @Test
  func aDeleteOfANoteWhoseLockSealedATextNotShownLeavesItOnce() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    try await editInTheStore(id, from: "A", to: "A, phone")
    try await locked(model, id: id)

    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    #expect(try await stored(id) != nil, "the delete took a text never shown")
    #expect(model.attentionLine == .changedBeforeDelete)
    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    #expect(try await stored(id) == nil, "the second delete left the note")
  }

  /// Where a delete is pressed of a locked note that a sync has given another device's lock since its text was shown.
  enum BehindTheLock: CaseIterable {
    /// The detail opens the note again, and has shown nothing of it yet.
    case openingAgain
    /// In the list, where the row's date alone has changed.
    case inTheList
    /// In the list, whose row showed the text itself, as no device had locked the note.
    case plainInTheList
    /// In the list too, after this device's own Lock and before that sync: of the open note, or of the plain one.
    case closedByItsOwnLock
    case lockedHere
  }

  @Test(arguments: BehindTheLock.allCases, ["secret, phone", "secret"])
  func aDeleteOfANoteWhoseNewTextALockHidLeavesItOnceAndOneOfTheTextThatWasShownDeletesIt(
    pressed: BehindTheLock, text: String
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "another note")
    let id =
      pressed == .plainInTheList || pressed == .lockedHere
      ? try await noted(model, "secret") : try await openLocked(model, "secret")
    await model.syncNow()
    if pressed == .closedByItsOwnLock { model.pressLock() }
    if pressed == .lockedHere {
      try await locked(model, id: id)
      await model.syncNow()
    }
    if pressed != .openingAgain { model.select(other) }
    await model.settled()
    try #require(model.isOpen(id) == [.openingAgain, .inTheList].contains(pressed))

    let elsewhere = try await lockElsewhere(id, text)
    await model.syncNow()
    // Behind the close of the copy, and ahead of the landing of the open that follows it
    let release = holdTheActs(of: model)
    try await waitUntil("the copy closed") { !model.isOpen(id) }
    let row = try #require(model.notes.first { $0.id == id })
    try #require(row.blob == elsewhere)
    try #require(model.detail?.text == (pressed == .openingAgain ? nil : "another note"))
    model.pressDelete(row)
    release()
    await model.settled()
    guard text != "secret" else {
      #expect(try await stored(id) == nil, "a lock of the text that was shown kept the note")
      #expect(model.attentionLine == .undoOffer)
      return
    }
    #expect(try await stored(id)?.blob == elsewhere, "the delete took a text never shown")
    #expect(model.attentionLine == .changedBeforeDelete)
    model.pressDelete(try #require(model.notes.first { $0.id == id }))
    await model.settled()
    #expect(try await stored(id) == nil, "the second delete left the note")
    #expect(model.attentionLine == .undoOffer)
  }

  /// The note is left as it opens again, so its new text is in an open copy that is on no screen until the note is
  /// selected.
  @Test(arguments: [false, true])
  func aDeleteOfANoteThatOpenedOnceItWasLeftLeavesItUntilItIsSelected(isSelected: Bool) async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "another note")
    let id = try await openLocked(model, "secret")
    await model.syncNow()
    _ = try await lockElsewhere(id, "secret, phone")
    await model.syncNow()
    let release = holdTheActs(of: model)
    try await waitUntil("the open that begins again") {
      model.detail == .opening(LockedLine(isWorking: true))
    }
    model.select(other)
    release()
    try await waitUntil("the end of the open") { model.isOpen(id) }
    await model.settled()
    if isSelected {
      model.select(id)
      try #require(model.detail == .copy(text: "secret, phone"))
      model.select(other)
    }

    model.pressDelete(try #require(model.notes.first { $0.id == id }))
    await model.settled()
    #expect(try await (stored(id) == nil) == isSelected)
    #expect(model.attentionLine == (isSelected ? .undoOffer : .changedBeforeDelete))
  }

  /// The sentence tells of one lock of another device's, and the next one arrives behind it. A password change of this
  /// device's own leaves that lock as it was said of.
  @Test
  func aDeleteOfANoteThatIsLockedAnewBehindTheSentenceOfTheLastOneAsksOnceMore() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "another note")
    let id = try await openLocked(model, "secret")
    await model.syncNow()
    model.select(other)
    for text in ["secret, phone", "secret, tablet"] {
      let elsewhere = try await lockElsewhere(id, text)
      await model.syncNow()
      await model.settled()
      model.pressDelete(try #require(model.notes.first { $0.id == id }))
      await model.settled()
      #expect(try await stored(id)?.blob == elsewhere, "the delete took a text never shown")
      #expect(model.attentionLine == .changedBeforeDelete)
    }
    try #require(await change(model, current: "pw", new: "pw2"))
    model.pressDelete(try #require(model.notes.first { $0.id == id }))
    await model.settled()
    #expect(try await stored(id) == nil, "the last delete left the note")
  }

  /// The press finds nothing to lock and says nothing, as the note is locked already, by another device's text.
  @Test
  func aDeleteOfANoteThatALockPressFoundLockedWithNothingSaidLeavesItOnce() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "another note")
    let id = try await noted(model, "A")
    let elsewhere = try NotesCrypto.sealLockedNote(
      "A, phone", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(
      try await otherStore().sealPlainNote(id: id, now: millisecondsSince1970()) { _ in elsewhere }
        .isSealed)
    model.pressLock()
    model.select(other)
    try await waitUntil("the press's end") { model.lockPress == nil }
    await model.settled()
    try #require(model.notes.first { $0.id == id }?.blob == elsewhere)

    model.pressDelete(try #require(model.notes.first { $0.id == id }))
    await model.settled()
    #expect(try await stored(id)?.blob == elsewhere, "the delete took a text never shown")
    #expect(model.attentionLine == .changedBeforeDelete)
    model.pressDelete(try #require(model.notes.first { $0.id == id }))
    await model.settled()
    #expect(try await stored(id) == nil, "the second delete left the note")
  }

  /// The edit typed behind the press goes on, so no sentence is said of the text that the note holds. Written, the edit is
  /// what the note holds, and the other text is in a copy; refused, the note holds that text still, and nothing shows it.
  @Test(arguments: [false, true])
  func aDeleteBehindAnEditThatWentOnOverAnotherDevicesLockTakesTheTypedTextAlone(isRefused: Bool)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    let elsewhere = try await replaceTheRow(of: id, with: "secret, phone")
    model.pressDelete(try #require(model.selectedNote))
    var isHeld = false
    let release = holdTheActs(of: model) { isHeld = true }
    try await waitUntil("the second of the delete's two acts") { isHeld && model.actsLeft == 2 }
    try type("secret, typed on", into: id, of: model)
    let releaseTheOpen = holdTheActs(of: model)
    if isRefused { try await refuseWrites() }
    release()
    try await waitUntil("the edit's end") {
      isRefused ? model.noteStoreFailure == .couldNotEdit : model.notes.count == 2
    }
    if isRefused { try await allowWrites() }
    try #require(try await (stored(id)?.blob == elsewhere) == isRefused)
    try #require(!model.isOpen(id))
    try #require(model.attentionLine == nil)

    model.pressDelete(try #require(model.selectedNote))
    releaseTheOpen()
    await model.settled()
    #expect(try await stored(id)?.blob == (isRefused ? elsewhere : nil))
    #expect(model.attentionLine == (isRefused ? .changedBeforeDelete : .undoOffer))
  }

  /// The session's password was tried on this device's own lock, and the prompt says nothing of the lock that came since.
  @Test
  func aDeleteAtAPromptThatStoodBeforeTheOtherDevicesLockLeavesTheNoteOnce() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    model.select(left.id)
    let prompt = Detail.prompt(LockedLine(failure: .lockedWithAnotherPassword))
    try await waitUntil("the prompt") { model.detail == prompt && model.besideTheActsLeft == 0 }
    // The note is not moved to the session's password where the server does not answer
    await line.set(.keyringReadsFail)
    await model.openLockedNote(id: left.id, password: "another password 12")
    await line.set(.none)
    try #require(model.detail == .copy(text: "sealed elsewhere"))
    model.pressLock()
    await model.settled()
    await model.openLockedNote(id: left.id)
    try await waitUntil("the prompt again") {
      model.detail == prompt && model.besideTheActsLeft == 0
    }
    let elsewhere = try await lockElsewhere(left.id, "sealed elsewhere, phone")
    await model.syncNow()
    await model.settled()
    try #require(model.selectedNote?.blob == elsewhere)
    try #require(model.detail == prompt)

    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    #expect(try await stored(left.id)?.blob == elsewhere, "the delete took a text never shown")
    #expect(model.attentionLine == .changedBeforeDelete)
  }

  enum PromptOver: CaseIterable {
    /// The prompt took the place of the text.
    case aNoteThatWasPlain
    case anOpenNoteChangedElsewhere
    /// The prompt stood over this device's own lock as the other one arrived, and says nothing of that.
    case aNoteItsOwnLockHadClosed
  }

  /// The session holds no password, so a note that is behind a lock asks for one at once. A second lock that arrives
  /// behind the prompt changes nothing on the screen.
  @Test(arguments: PromptOver.allCases, [false, true])
  func aDeleteAtAPromptTakesTheNoteWhereThePromptCameWithTheOtherDevicesLock(
    prompt: PromptOver, isLockedOnceMore: Bool
  ) async throws {
    defer { keychain.delete() }
    let first = try await launched()
    let id = try await noted(first, "A")
    if prompt != .aNoteThatWasPlain { try await locked(first, id: id) }
    await first.syncNow()
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    if prompt != .aNoteThatWasPlain {
      // With no answer of the server the password typed is not the session's
      await line.set(.keyringReadsFail)
      await model.openLockedNote(id: id, password: "pw")
      await line.set(.none)
    }
    try #require(!model.hasVerifiedPassword)
    try #require(model.detail?.text == "A")
    if prompt == .aNoteItsOwnLockHadClosed {
      model.pressLock()
      await model.settled()
    }
    for text in isLockedOnceMore ? ["A, phone", "A, tablet"] : ["A, phone"] {
      let elsewhere = try await lockElsewhere(id, text)
      await model.syncNow()
      await model.settled()
      try #require(model.selectedNote?.blob == elsewhere)
      try #require(model.detail == .prompt(LockedLine()))
    }

    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    let asksOnceMore = prompt == .aNoteItsOwnLockHadClosed || isLockedOnceMore
    #expect(try await (stored(id) != nil) == asksOnceMore)
    #expect(model.attentionLine == (asksOnceMore ? .changedBeforeDelete : .undoOffer))
  }

  /// The editor is gone and the prompt of the other device's lock stands, so that lock is what the screen showed.
  @Test
  func aDeleteAtThePromptOfAnotherDevicesLockTakesTheNoteWhateverWasTypedBefore() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    try await refuseWrites()
    try await edit("Ab", into: id, of: model)
    try await allowWrites()
    let blob = try NotesCrypto.sealLockedNote(
      "from elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    try await api.saveElsewhere(id, lock: blob, updatedAt: millisecondsSince1970())
    await model.syncNow()
    await model.settled()
    try #require(model.selectedNote?.isLocked == true)
    try #require(!model.isOpen(id))
    try await waitUntil("the prompt") {
      model.detail == .prompt(LockedLine(failure: .lockedWithAnotherPassword))
    }

    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    #expect(try await stored(id) == nil, "the lock on the screen kept the note")
    #expect(model.attentionLine == .undoOffer)
  }

  @Test
  func anEditTypedAfterADeleteGoesOnWithTheNoteThatStaysAndEndsTheSentence() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    try await editInTheStore(id, from: "A", to: "A, phone")
    let release = holdTheActs(of: model)
    model.pressDelete(try #require(model.selectedNote))
    try type("Ab", into: id, of: model)
    release()
    await model.settled()
    #expect(try await stored(id)?.text == "Ab")
    #expect(copiedTexts(model) == ["A, phone"])
    #expect(model.attentionLine == nil)
  }

  /// Only a derivation tells whether the lock holds the text that was shown, and what is asked for behind the press has
  /// its turn before that has ended.
  @Test(arguments: ["secret", "secret, phone"])
  func aDeleteThatOpensAnotherDevicesLockHoldsUpNothingAskedForBehindIt(text: String) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    let blob = try await replaceTheRow(of: id, with: text)
    await derivations.close()
    model.pressDelete(try #require(model.selectedNote))
    var thereBehindThePress: LockedNote?
    model.act { thereBehindThePress = try? await self.stored(id)?.blob }
    try await waitUntil("the next act, as the derivation waits") { thereBehindThePress == blob }
    try await waitUntil("the look's derivation") { await derivations.heldCount == 1 }
    #expect(model.attentionLine == nil)

    await derivations.open()
    await model.settled()
    #expect(try await (stored(id) == nil) == (text == "secret"))
    #expect(model.attentionLine == (text == "secret" ? .undoOffer : .changedBeforeDelete))
  }

  enum WrittenWhileTheLockOpens: CaseIterable {
    case aPasswordChange
    case anEditOfTheTextShown
    case anEditOverAnotherText
  }

  /// This device writes the note between the delete's two acts. What it seals under another password is the same note, and
  /// what is typed behind the press goes with the note that the delete takes, or on with the one that it leaves.
  @Test(arguments: WrittenWhileTheLockOpens.allCases)
  func whatThisDeviceWritesWhileADeleteOpensAnotherDevicesLockIsNoOtherDevicesChange(
    written: WrittenWhileTheLockOpens
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    let text = written == .anEditOverAnotherText ? "secret, phone" : "secret"
    _ = try await replaceTheRow(of: id, with: text)
    await line.holdNextKeyringPutAnswer()
    let attempt =
      written == .aPasswordChange ? Task { await change(model, current: "pw", new: "pw2") } : nil
    if attempt != nil {
      try await waitUntil("the PUT of the change") { await line.heldPutCount == 1 }
    }
    let release = holdTheActs(of: model)
    model.pressDelete(try #require(model.selectedNote))
    if attempt != nil {
      await line.releaseHeldPut()
      try await waitUntil("the commit behind the delete's first act") { model.actsLeft == 3 }
    } else {
      try type("secret, typed on", into: id, of: model)
    }
    release()
    await model.settled()

    let isDeleted = written != .anEditOverAnotherText
    #expect(try await (stored(id) == nil) == isDeleted)
    #expect(model.attentionLine == (isDeleted ? .undoOffer : nil))
    if !isDeleted { #expect(try await sealedText(id) == "secret, typed on") }
    _ = await attempt?.value
  }

  /// Nothing on the screen says it, as the typed text goes on in the note.
  @Test
  func aDeleteThatEndsWithNothingDoneAsTheNoteWasTypedIntoHasItsLineInTheLog() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    _ = try await replaceTheRow(of: id, with: "secret, phone")
    let log = SystemLog(of: "store")
    let release = holdTheActs(of: model)
    model.pressDelete(try #require(model.selectedNote))
    try type("secret, typed on", into: id, of: model)
    release()
    await model.settled()
    try #require(try await sealedText(id) == "secret, typed on")
    try #require(model.attentionLine == nil)
    _ = try await log.lines(with: "the line of the delete") {
      $0.contains("note \(id) was not deleted: another device's lock in it")
    }
  }

  /// The prompt stood over the first lock. The sentence that the cancelled sheet leaves is said of the second one.
  @Test
  func aDeleteBehindTheSentenceOfACancelledLockSheetTakesTheLockThatItIsSaidOf() async throws {
    defer { keychain.delete() }
    _ = try await noted(try await launched(), "other")
    let model = try await relaunched()
    let id = try await noted(model, "A")
    await model.syncNow()
    _ = try await lockElsewhere(id, "from elsewhere")
    try await edit("Ax", into: id, of: model)
    model.pressLock()
    await model.syncNow()
    let second = try await lockElsewhere(id, "from elsewhere, later")
    await model.syncNow()
    try #require(model.selectedNote?.blob == second)
    await line.set(.keyringReadsFail)
    await model.submitLockSheet(noteID: id, password: "pw")
    model.lockSheetDismissed()
    await model.settled()
    try #require(model.lockPress == LockPress(noteID: id, failure: .lockedElsewhereFirst))

    await delete(try #require(model.selectedNote), of: model)
    #expect(try await stored(id) == nil, "the delete asks once more for what the sentence said")
    #expect(model.attentionLine == .undoOffer)
  }

  /// The Mac's menu item, which is there whatever the list shows.
  @Test
  func theMenusDeleteTakesTheSelectedNoteWhereItsRowCanBeSeenAndNoOther() async throws {
    defer { keychain.delete() }
    _ = try await noted(try await launched(), "apple")
    let model = try await relaunched(idiom: .mac)
    model.select(nil)
    #expect(!model.isDeleteNoteEnabled, "nothing is selected")
    await theNextMillisecond()
    let id = try await noted(model, "banana")
    #expect(model.isDeleteNoteEnabled)
    model.searchQuery = "apple"
    #expect(!model.isDeleteNoteEnabled, "the search hides the note")
    model.pressDeleteOfTheSelectedNote()
    await model.settled()
    #expect(try await stored(id) != nil)

    model.searchQuery = ""
    model.pressLock()
    try #require(model.lockSheet != nil)
    #expect(!model.isDeleteNoteEnabled, "the lock sheet stands over the list")
    model.lockSheetDismissed()
    model.pressDeleteOfTheSelectedNote()
    await model.settled()
    #expect(try await stored(id) == nil)
    #expect(Set(model.notes.map(\.text)) == ["apple"])
  }

  /// What had the note gone from the list, before another device's lock of a changed text brought it back.
  enum GoneBefore: CaseIterable {
    case theDeleteOfThePlainNote
    case theDeleteOfTheOpenNote
    /// The other device's own, which closes the open copy once the row has left the list.
    case anotherDevicesDeleteOfTheOpenNote
  }

  @Test(arguments: GoneBefore.allCases)
  func aDeleteOfANoteThatAnotherDevicesLockBroughtBackLeavesItOnce(gone: GoneBefore) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id =
      gone == .theDeleteOfThePlainNote
      ? try await noted(model, "secret") : try await openLocked(model, "secret")
    await model.syncNow()
    let elsewhere: LockedNote
    if gone == .anotherDevicesDeleteOfTheOpenNote {
      try await api.saveElsewhere(id, blob: nil)
      await model.syncNow()
      await model.settled()
      try #require(model.notes.isEmpty)
      elsewhere = try await lockElsewhere(id, "secret, phone")
    } else {
      elsewhere = try await lockElsewhere(id, "secret, phone")
      await delete(try #require(model.selectedNote), of: model)
      try #require(model.notes.isEmpty)
    }
    await model.syncNow()
    await model.settled()

    await delete(try #require(model.notes.first { $0.id == id }), of: model)
    #expect(try await stored(id)?.blob == elsewhere, "the delete took a text never shown")
    #expect(model.attentionLine == .changedBeforeDelete)
    await delete(try #require(model.notes.first { $0.id == id }), of: model)
    #expect(try await stored(id) == nil, "the second delete left the note")
  }

  @Test
  func aQuitWaitsForADeleteThatOpensAnotherDevicesLock() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    _ = try await replaceTheRow(of: id, with: "secret")
    await derivations.close()
    model.pressDelete(try #require(model.selectedNote))
    try await waitUntil("the look's derivation") { await derivations.heldCount == 1 }
    // The look alone is left to wait for
    try await waitUntil("the end of the delete's own act") { model.actsLeft == 0 }

    let quit = try #require(model.finishWritingBeforeQuit(), "a quit found nothing to wait for")
    await derivations.open()
    await quit.value
    #expect(try await stored(id) == nil, "the app quit before the delete")
  }

  /// The second edit writes the copy anew that the first one made, over another device's lock.
  @Test
  func aDeleteOfATypedCopyBehindAnEditThatGoesIntoItTakesIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    let blob = try NotesCrypto.sealLockedNote(
      "from elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 2) { _ in blob }.isSealed)
    let releaseTheFirst = holdTheActs(of: model)
    try type("Ab", into: id, of: model)
    let releaseTheSecond = holdTheActs(of: model)
    try type("Abc", into: id, of: model)
    releaseTheFirst()
    try await waitUntil("the copy of the first edit") { copiedTexts(model) == ["Ab"] }

    model.pressDelete(try #require(model.notes.first { $0.id != id }))
    releaseTheSecond()
    await model.settled()
    #expect(copiedTexts(model) == [], "this device's own typing kept the copy")
    #expect(model.attentionLine == .undoOffer)
  }

  @Test
  func theNoteThatADeleteLeftStaysInTheSearchThatFoundIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "apple")
    model.select(nil)
    await model.settled()
    try await editInTheStore(id, from: "apple", to: "banana")
    model.searchQuery = "apple"
    model.pressDelete(try #require(model.visibleNotes.first))
    await model.settled()
    #expect(model.attentionLine == .changedBeforeDelete)
    #expect(model.visibleNotes.map(\.text) == ["banana"])
  }

  @Test
  func theSentenceOfANoteThatADeleteLeftIsNotSaidUnderAnotherOpenNote() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "A")
    try await editInTheStore(id, from: "A", to: "A, phone")
    let release = holdTheActs(of: model)
    model.pressDelete(try #require(model.selectedNote))
    model.select(other)
    release()
    await model.settled()
    #expect(model.attentionLine == .changedBeforeDelete)
    #expect(model.attentionLineUnderNote == nil)
    model.pressDelete(try #require(model.notes.first { $0.id == id }))
    await model.settled()
    #expect(try await stored(id) == nil)
  }

  enum EndOfTheSentence: CaseIterable {
    case undo
    case refusedNewNote
    case typing
    case anotherNote
    case left
    case anotherDelete
    case gone
  }

  @Test(arguments: EndOfTheSentence.allCases)
  func theSentenceOfANoteThatADeleteLeftEndsWith(end: EndOfTheSentence) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let gone = try await noted(model, "gone")
    let other = try await noted(model, "other")
    let id = try await noted(model, "A")
    try await editInTheStore(id, from: "A", to: "A, phone")
    model.pressDelete(try #require(model.notes.first { $0.id == gone }))
    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    try #require(model.attentionLine == .changedBeforeDelete)
    #expect(model.attentionLineUnderNote == .changedBeforeDelete)

    switch end {
    case .undo: model.undoDelete()
    case .refusedNewNote:
      try await refuseWrites()
      await model.openNewNote()
      #expect(model.attentionLine == .storeFailure(.couldNotCreate))
    case .typing: try await edit("A, phone, typed on", into: id, of: model)
    case .anotherNote: model.select(other)
    case .left: model.select(nil)
    case .anotherDelete: model.pressDelete(try #require(model.notes.first { $0.id == other }))
    case .gone:
      try await deleteInTheStore(id)
      await model.syncNow()
    }
    await model.settled()
    #expect(model.attentionLine != .changedBeforeDelete)
  }

  /// The second edit brings back the text from before the first, so each read that lands before the first is written
  /// holds what the editor shows, though both edits wait.
  @Test
  func keysTypedFasterThanTheStoreTakesThemMakeNoCopy() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    let releaseTheFirst = holdTheActs(of: model)
    try type("Ab", into: id, of: model)
    let releaseTheSecond = holdTheActs(of: model)
    try type("A", into: id, of: model)
    await model.syncNow()
    releaseTheFirst()
    try await waitUntil("the first edit in the list") { model.notes.map(\.text) == ["Ab"] }
    #expect(model.detail?.text == "A", "the editor went back to an edit before the last")

    try type("Ac", into: id, of: model)
    releaseTheSecond()
    await model.settled()
    #expect(try await storedRows().map(\.text) == ["Ac"])
    #expect(model.detail?.text == "Ac")
  }

  @Test
  func anEditTheStoreTakesAfterOneItRefusedMakesNoCopy() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    try await refuseWrites()
    try await edit("Ab", into: id, of: model)
    #expect(model.noteStoreFailure == .couldNotEdit)
    try await allowWrites()

    try await edit("Abc", into: id, of: model)
    #expect(try await storedRows().map(\.text) == ["Abc"])
    #expect(model.noteStoreFailure == nil)
  }

  @Test
  func anEditTypedAfterTheNotesOwnPushWasAnsweredMakesNoCopy() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    try await edit("Ab", into: id, of: model)
    await model.syncNow()
    try #require(await api.row(id)?.saveNumber == 2)

    try await edit("Abc", into: id, of: model)
    #expect(try await storedRows().map(\.text) == ["Abc"])
  }

  @Test
  func anEditTypedAfterTheNotesDeleteWasUndoneMakesNoCopy() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    try await edit("Ab", into: id, of: model)
    await delete(try #require(model.selectedNote), of: model)
    model.undoDelete()
    await model.settled()

    try await edit("Abc", into: id, of: model)
    #expect(try await storedRows().map(\.text) == ["Abc"])
  }

  @Test
  func editsWhoseActsRunOnceTheirNoteWasLeftMakeNoCopy() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "A")
    let release = holdTheActs(of: model)
    try type("Ab", into: id, of: model)
    try type("Abc", into: id, of: model)
    model.select(other)
    release()
    await model.settled()
    #expect(Set(try await storedRows().map(\.text)) == ["Abc", "other"])
  }

  @Test
  func aNoteLeftAndOpenedAgainWhileItsEditsWaitGoesOnFromTheLastOne() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "A")
    let releaseTheFirst = holdTheActs(of: model)
    try type("Ab", into: id, of: model)
    let releaseTheSecond = holdTheActs(of: model)
    try type("Abc", into: id, of: model)
    model.select(other)
    model.select(id)
    #expect(model.detail?.text == "Abc", "the editor shows the text from before the edits")

    try await refuseWrites()
    releaseTheFirst()
    try await waitUntil("the first edit's refusal") { model.noteStoreFailure == .couldNotEdit }
    #expect(model.detail?.text == "Abc", "a refused edit is shown over the one typed after it")
    try await allowWrites()
    releaseTheSecond()
    await model.settled()
    #expect(model.detail?.text == "Abc")
    #expect(model.noteStoreFailure == nil)
    try await edit("Abcd", into: id, of: model)
    #expect(Set(try await storedRows().map(\.text)) == ["Abcd", "other"])
  }

  @Test
  func aNoteLeftWithARefusedEditShowsTheEditThatWaitsBehindItToOneWhoComesBack() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "A")
    try await refuseWrites()
    try await edit("Ab", into: id, of: model)
    try #require(model.noteStoreFailure == .couldNotEdit)
    let release = holdTheActs(of: model)
    try type("Abc", into: id, of: model)
    model.select(other)
    model.select(id)
    #expect(model.detail?.text == "Abc", "the editor shows the text from before the edits")

    try await allowWrites()
    release()
    await model.settled()
    #expect(model.detail?.text == "Abc")
    #expect(Set(try await storedRows().map(\.text)) == ["Abc", "other"])
  }

  @Test
  func aRefusedEditTypedOnOverATextTheSyncReplacedMeanwhileKeepsBoth() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let (id, _, phoneKeychain) = try await noteEditedOnAnotherDevice(model)
    defer { phoneKeychain.delete() }
    try await refuseWrites()
    try await edit("Ax", into: id, of: model)
    try await allowWrites()
    await model.syncNow()
    try #require(model.selectedNote?.text == "A, phone", "the sync did not bring the other edit")
    #expect(model.detail?.text == "Ax", "the refused typing left the screen")

    try await edit("Axy", into: id, of: model)
    #expect(model.notes.first { $0.id == id }?.text == "Axy")
    #expect(copiedTexts(model) == ["A, phone"])
    #expect(model.noteStoreFailure == nil)
  }

  private func textView(in view: UIView) -> UITextView? {
    view as? UITextView ?? view.subviews.lazy.compactMap { textView(in: $0) }.first
  }

  /// `view` in a window on the simulator's screen until the test ends.
  private func onScreen(_ view: some View) async throws -> UIWindow {
    let scene = try #require(
      UIApplication.shared.connectedScenes.first as? UIWindowScene, "the test's app has no scene")
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView: view)
    window.makeKeyAndVisible()
    try TemporaryFolder.ofThisTest().atTheTestsEnd {
      await MainActor.run { window.isHidden = true }
    }
    return window
  }

  /// The editor of `model`'s open note, on the simulator's screen until the test ends.
  private func editorOnScreen(of model: AppModel) async throws -> UITextView {
    let window = try await onScreen(ContentView(model: model))
    try await waitUntil("the editor") { textView(in: window) != nil }
    return try #require(textView(in: window))
  }

  @Test
  func aKeyTypedOnceTheEditorShowsTheTextTheSyncBroughtMakesNoCopy() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let (id, _, phoneKeychain) = try await noteEditedOnAnotherDevice(model)
    defer { phoneKeychain.delete() }
    let editor = try await editorOnScreen(of: model)
    try #require(editor.text == "A")
    await model.syncNow()
    try await waitUntil("the pulled text in the editor") { editor.text == "A, phone" }

    editor.insertText("!")
    await model.settled()
    #expect(model.notes.first { $0.id == id }?.text == "A, phone!")
    #expect(copiedTexts(model) == [])
  }

  @Test
  func theEditorShowsAPulledTextThatDiffersInItsBytesAlone() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "caf\u{E9}")
    await model.syncNow()
    let editor = try await editorOnScreen(of: model)
    try #require(Array(editor.text.utf8) == Array("caf\u{E9}".utf8))
    let key = try #require(try await keychain.masterKey())
    try await api.saveElsewhere(
      id, blob: try NotesCrypto.encryptNote("cafe\u{301}", id: id, key: key))

    await model.syncNow()
    try await waitUntil("the pulled bytes in the editor") {
      Array(editor.text.utf8) == Array("cafe\u{301}".utf8)
    }
    editor.insertText("!")
    await model.settled()
    let typed = try #require(model.notes.first { $0.id == id }?.text)
    #expect(Array(typed.utf8) == Array("cafe\u{301}!".utf8))
    #expect(copiedTexts(model) == [])
  }

  /// The model's list is ahead of the editor until the editor's next update: the key comes between the two.
  @Test
  func aKeyTypedAsTheEditorStillShowsTheTextBeforeTheReadsKeepsBoth() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let (id, _, phoneKeychain) = try await noteEditedOnAnotherDevice(model)
    defer { phoneKeychain.delete() }
    let editor = try await editorOnScreen(of: model)
    var shown: String?
    func typeOnceTheListIsAhead() {
      afterTheNextChange(ofTheRouteOf: model) {
        guard model.detail?.text == "A, phone" else { return typeOnceTheListIsAhead() }
        shown = editor.text
        editor.insertText("x")
      }
    }
    typeOnceTheListIsAhead()
    await model.syncNow()
    try await waitUntil("the key") { shown != nil }
    try #require(shown == "A", "the editor was as far as the list")

    await model.settled()
    #expect(model.notes.first { $0.id == id }?.text == "Ax")
    #expect(copiedTexts(model) == ["A, phone"])
  }

  /// Presses a button of the bar over the keyboard.
  private func press(_ button: String, over editor: UITextView) throws {
    func buttons(in view: UIView) -> [UIButton] {
      view.subviews.flatMap { ($0 as? UIButton).map { [$0] } ?? buttons(in: $0) }
    }
    let bar = try #require(editor.inputAccessoryView)
    let pressed = buttons(in: bar).first { $0.accessibilityIdentifier == button }
    try #require(pressed, "no button \(button)").sendActions(for: .touchUpInside)
  }

  /// A curly quote or a long dash is another character in Markdown.
  @Test
  func quotesAndDashesStayAsTheyAreTyped() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "typed")
    let editor = try await editorOnScreen(of: model)
    #expect(editor.smartQuotesType == .no)
    #expect(editor.smartDashesType == .no)
  }

  @Test(arguments: [false, true])
  func aMarkdownButtonPressedInANewNoteIsWritten(hasKeyboard: Bool) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    await model.openNewNote()
    let editor = try await editorOnScreen(of: model)
    if hasKeyboard {
      try await waitUntil("the focus") { editor.isFirstResponder }
    } else {
      editor.resignFirstResponder()
    }
    try press("Markdown Bold", over: editor)
    #expect(editor.text == "****")
    #expect(editor.selectedRange == NSRange(location: 2, length: 0))
    #expect(model.detail?.text == "****")
    editor.insertText("hi")
    await model.settled()
    #expect(model.selectedNote?.text == "**hi**")
  }

  /// The caret stands behind the words, or in them as where an input method lets one of them be chosen anew.
  @Test(arguments: [
    ("Markdown Bold", 2, "one ㄓㄨ**hi**"), ("Markdown Bold", 1, "one ㄓ**hi**ㄨ"),
    ("Markdown Italic", 2, "one ㄓㄨ*hi*"), ("Markdown Code", 2, "one ㄓㄨ`hi`"),
    ("Markdown Link", 2, "one ㄓㄨ[hi](url)"), ("Markdown Heading", 2, "### one ㄓㄨhi"),
    ("Markdown Heading", 1, "### one ㄓhiㄨ"), ("Markdown List", 2, "- one ㄓㄨhi"),
  ])
  func wordsBeingComposedAsAMarkdownButtonIsPressedStayAndTheNextKeyTakesNoneOfThem(
    button: String, caret: Int, written: String
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "one ")
    let editor = try await editorOnScreen(of: model)
    try #require(editor.becomeFirstResponder())
    editor.setMarkedText("ㄓㄨ", selectedRange: NSRange(location: caret, length: 0))
    try #require(editor.markedTextRange != nil, "the simulator's editor composes nothing")

    try press(button, over: editor)
    #expect(editor.markedTextRange == nil, "the press left the words being composed")
    editor.insertText("hi")
    await model.settled()
    #expect(try await stored(id)?.text == written)
  }

  @Test
  func undoTakesBackAMarkdownButtonsPressAndThenWhatWasTypedBeforeIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "one two")
    let editor = try await editorOnScreen(of: model)
    editor.insertText("!")
    await model.settled()
    editor.selectedRange = NSRange(location: 4, length: 3)
    try press("Markdown Bold", over: editor)
    #expect(editor.text == "one **two**!")
    await model.settled()
    #expect(model.notes.first { $0.id == id }?.text == "one **two**!")

    let history = try #require(editor.undoManager)
    history.undo()
    #expect(editor.text == "one two!", "the undo took away something else than the marks")
    #expect(editor.selectedRange == NSRange(location: 4, length: 3))
    history.redo()
    #expect(editor.text == "one **two**!")
    history.undo()
    history.undo()
    #expect(editor.text == "one two")
    await model.settled()
    #expect(model.notes.first { $0.id == id }?.text == "one two", "the undo is not in the note")
  }

  @Test
  func anUndoAfterTheSyncBroughtAnotherTextChangesNothingInIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "one two")
    let editor = try await editorOnScreen(of: model)
    editor.insertText(" three")
    await model.settled()
    await model.syncNow()
    let key = try #require(try await keychain.masterKey())
    try await api.saveElsewhere(id, blob: try NotesCrypto.encryptNote("A, phone", id: id, key: key))
    await model.syncNow()
    try await waitUntil("the pulled text in the editor") { editor.text == "A, phone" }

    let history = try #require(editor.undoManager)
    if history.canUndo { history.undo() }
    #expect(editor.text == "A, phone", "the undo is of an edit of the text before")
    #expect(copiedTexts(model) == [])
  }

  /// What the server's row of `id` holds of a locked note, nil where it holds none.
  private func uploadedLock(_ id: String) async throws -> LockedNote? {
    guard let blob = await api.row(id)?.blob, NotesCrypto.isLockedNote(blob) else { return nil }
    return try NotesCrypto.decryptLockedNote(
      blob, id: id, key: try #require(try await keychain.masterKey()))
  }

  /// Locks `id` on the server under this account's password with `text` in it, as another device does.
  private func lockElsewhere(_ id: String, _ text: String) async throws -> LockedNote {
    let blob = try NotesCrypto.sealLockedNote(
      text, key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try await api.saveElsewhere(id, lock: blob, updatedAt: millisecondsSince1970())
    return blob
  }

  @Test
  func keysTypedIntoAPlainNoteThatASyncLockedGoIntoOneCopyThoughTheNoteOpensByItself() async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    let blob = try await lockElsewhere(id, "from elsewhere")
    let release = holdTheActs(of: model)
    try type("Ax", into: id, of: model)
    try type("Axy", into: id, of: model)
    await model.syncNow()

    release()
    await model.settled()
    try await waitUntil("the open by itself") { model.isOpen(id) }
    #expect(try await stored(id)?.blob == blob, "the edits replaced the other device's lock")
    #expect(copiedTexts(model) == ["Axy"])
    #expect(model.detail == .copy(text: "from elsewhere"))
    #expect(model.noteStoreFailure == nil)
    #expect(model.attentionLine == nil, "the copy is said on the screen")
    try await edit("from elsewhere!", into: id, of: model)
    #expect(try await sealedText(id) == "from elsewhere!")
    #expect(copiedTexts(model) == ["Axy"])
  }

  /// The first key's write finds the lock, and the editor still stands over the plain note as the second is typed.
  @Test
  func aKeyTypedBeforeTheListShowsAnotherDevicesLockGoesIntoTheCopyOfTheKeyBeforeIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "A")
    let blob = try NotesCrypto.sealLockedNote(
      "from elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in blob }.isSealed)
    try await refuseReadsOfTheListOnceARowIsMade(spoiling: other)

    try await edit("Ax", into: id, of: model)
    try #require(model.noteStoreFailure == .couldNotRead, "a read of the list landed")
    #expect(model.detail == .plain(text: "Ax"))
    try await edit("Axy", into: id, of: model)
    try await readTheListAgain(spoiled: other)
    await model.syncNow()
    #expect(copiedTexts(model) == ["Axy"], "one spell of typing made two copies")
    #expect(try await stored(id)?.blob == blob)
  }

  @Test
  func keysTypedIntoANoteAnotherDeviceDeletedBringItBackOnTheServerToo() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    // Deleted here once and brought back: what is typed after that is no edit of a note deleted here
    await delete(try #require(model.selectedNote), of: model)
    model.undoDelete()
    await model.settled()
    await model.syncNow()
    try await api.saveElsewhere(id, blob: nil)
    let release = holdTheActs(of: model)
    try type("Ax", into: id, of: model)
    await model.syncNow()
    try #require(try await stored(id) == nil, "the sync did not bring the delete")

    release()
    await model.settled()
    #expect(model.notes.map(\.text) == ["Ax"])
    #expect(model.detail == .plain(text: "Ax"))
    #expect(model.noteStoreFailure == nil)
    await model.syncNow()
    #expect(await api.row(id)?.isDeleted == false, "the note stays deleted on the server")
  }

  enum LostNote: CaseIterable {
    case locked
    case deleted
  }

  /// All of the text is deleted in the editor while another device locks or deletes the note. `isTypedBefore` has a text
  /// typed first, which the emptying follows.
  @Test(arguments: LostNote.allCases, [false, true])
  func anEmptiedNoteThatAnotherDeviceLockedOrDeletedMakesNoNote(
    _ lost: LostNote, isTypedBefore: Bool
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    var blob: LockedNote?
    switch lost {
    case .locked:
      blob = try await lockElsewhere(id, "from elsewhere")
    case .deleted:
      try await api.saveElsewhere(id, blob: nil)
    }
    let release = holdTheActs(of: model)
    if isTypedBefore { try type("Ax", into: id, of: model) }
    try type("", into: id, of: model)
    await model.syncNow()
    let log = SystemLog(of: "store")

    release()
    await model.settled()
    #expect(model.noteStoreFailure == nil)
    switch (lost, isTypedBefore) {
    case (.locked, false):
      #expect(try await storedRows().map(\.blob) == [blob])
    case (.locked, true):
      #expect(copiedTexts(model) == ["Ax"], "the text typed before is kept as it was written")
    case (.deleted, false):
      #expect(try await storedRows() == [])
    case (.deleted, true):
      #expect(try await stored(id)?.text == "", "the note that is back takes the edit as any other")
    }
    guard !isTypedBefore else { return }
    _ = try await log.lines(with: "the edit's line") {
      $0.contains("an edit of note \(id) was not written: it left no text")
    }
  }

  /// Uploaded, its row is gone as well by the time the edit is written: the sync pushed the delete.
  @Test(arguments: [false, true])
  func anEditWhoseTurnComesAfterTheNoteWasDeletedHereIsNotWrittenAndTheLogSaysSo(
    isUploaded: Bool
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "typed")
    if isUploaded { await model.syncNow() }
    let row = try #require(model.selectedNote)
    let log = SystemLog(of: "store")
    let releaseTheDelete = holdTheActs(of: model)
    model.pressDelete(row)
    let releaseTheEdit = holdTheActs(of: model)
    try type("typed, a private word", into: id, of: model)
    releaseTheDelete()
    try await waitUntil("the delete") { model.undoOffer != nil }
    await model.syncNow()
    try #require(try await rowCount(id) == 0)

    releaseTheEdit()
    await model.settled()
    #expect(try await rowCount(id) == 0, "the edit brought back a note deleted here")
    #expect(model.notes.isEmpty)
    #expect(model.noteStoreFailure == nil)
    #expect(model.storeFailures.isEmpty)
    let said = try await log.lines(with: "the edit's line") {
      $0.contains(id) && $0.contains("was not written: the note was deleted")
    }
    #expect(!said.contains { $0.contains("private word") })
  }

  /// Calls `act` with the first change of what the screen is given, once the main actor is free of what made it and
  /// before the screen follows: SwiftUI's update waits for the run loop's next turn, and a block of the loop does not.
  private func afterTheNextChange(
    ofTheRouteOf model: AppModel, _ act: @escaping @MainActor () -> Void
  ) {
    withObservationTracking {
      _ = model.route
    } onChange: {
      RunLoop.main.perform { MainActor.assumeIsolated { act() } }
    }
  }

  /// From the next new row on, every read of the list is refused.
  private func refuseReadsOfTheListOnceARowIsMade(spoiling other: String) async throws {
    try await exec(
      "CREATE TRIGGER spoil AFTER INSERT ON notes "
        + "BEGIN UPDATE notes SET edited_at = 'no time' WHERE id = '\(other)'; END")
  }

  /// From the next write of the row of `id` on, every read of the list is refused.
  private func refuseReadsOfTheListOnceWritten(_ id: String, spoiling other: String) async throws {
    try await exec(
      "CREATE TRIGGER spoil AFTER UPDATE ON notes WHEN NEW.id = '\(id)' "
        + "BEGIN UPDATE notes SET edited_at = 'no time' WHERE id = '\(other)'; END")
  }

  private func readTheListAgain(spoiled other: String) async throws {
    try await exec("DROP TRIGGER spoil", "UPDATE notes SET edited_at = 1 WHERE id = '\(other)'")
  }

  @Test
  func theEditorDoesNotComeBackOverTheTextOfANoteJustLockedThoughNoReadOfTheListLands()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "secret")
    try await refuseReadsOfTheListOnceWritten(id, spoiling: other)

    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress == nil }
    #expect(
      model.detail == .lockedLook(LockedLine()), "the editor takes a key over the sealed note")
    await model.settled()
    try #require(model.noteStoreFailure == .couldNotRead, "a read of the list landed")
    #expect(model.selectedNote?.isLocked == true)

    try await readTheListAgain(spoiled: other)
    await model.syncNow()
    #expect(model.detail == .lockedLook(LockedLine()))
    #expect(try await sealedText(id) == "secret")
  }

  @Test(arguments: [false, true])
  func
    theEditorDoesNotComeBackOverTheTextOfANoteAPressFindsLockedElsewhereThoughNoReadOfTheListLands(
      isTypedInto: Bool
    ) async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "secret")
    // Sent, or the press would tell of a copy a push may have made
    await model.syncNow()
    let blob = try NotesCrypto.sealLockedNote(
      "from elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    try await refuseReadsOfTheListOnceWritten(id, spoiling: other)
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in blob }.isSealed)
    if isTypedInto { try await edit("secret, typed on", into: id, of: model) }
    try #require(model.selectedNote?.isLocked == false, "the list shows the lock before the press")

    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress == nil }
    #expect(model.selectedNote?.isLocked == true, "the editor takes a key over the locked note")
    await model.settled()
    try #require(model.noteStoreFailure == .couldNotRead, "a read of the list landed")
    #expect(model.selectedNote?.isLocked == true)

    try await readTheListAgain(spoiled: other)
    await model.syncNow()
    #expect(try await stored(id)?.blob == blob)
    let copies = model.notes.filter { $0.id != id && $0.id != other }
    #expect(copies.count == (isTypedInto ? 1 : 0))
    for copy in copies {
      #expect(try await sealedText(copy.id).hasSuffix("\n\nsecret, typed on"))
    }
  }

  enum LockThatFails: CaseIterable {
    case aPress
    case aSheetCancelledAfterItsTry
  }

  /// The try cannot reach the server, and the note is locked by another device by then.
  @Test(arguments: LockThatFails.allCases)
  func aLockThatFailsOverAnotherDevicesLockShowsTheNoteLockedThoughNoReadOfTheListLands(
    lock: LockThatFails
  ) async throws {
    defer { keychain.delete() }
    var model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "secret")
    await model.syncNow()
    if lock == .aSheetCancelledAfterItsTry {
      // The session of a relaunch holds no password, so its press asks for one
      model = try await relaunched()
      model.select(id)
      await model.settled()
    }
    let blob = try NotesCrypto.sealLockedNote(
      "from elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    try await refuseReadsOfTheListOnceWritten(id, spoiling: other)
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in blob }.isSealed)
    try await edit("secret, typed on", into: id, of: model)
    await line.set(.keyringReadsFail)

    model.pressLock()
    if lock == .aSheetCancelledAfterItsTry {
      await model.submitLockSheet(noteID: id, password: "pw")
      try #require(model.lockSheet == LockSheet(noteID: id, failure: .noConnectionToLock))
      try #require(
        model.selectedNote?.isLocked == false, "the list shows the lock before the sheet goes")
      model.lockSheetDismissed()
    }
    try await waitUntil("the lock's sentence") { model.lockPress?.failure != nil }
    #expect(model.selectedNote?.isLocked == true, "the editor takes a key over the locked note")
    await model.settled()
    try #require(model.noteStoreFailure == .couldNotRead, "a read of the list landed")
    #expect(model.selectedNote?.isLocked == true)
    #expect(model.lockPress == LockPress(noteID: id, failure: .lockedElsewhereFirst))

    try await readTheListAgain(spoiled: other)
    #expect(try await stored(id)?.blob == blob)
    #expect(try await storedRows().contains { $0.text?.hasSuffix("secret, typed on") == true })
  }

  /// The text sealed in the row of `id`.
  private func sealedText(_ id: String) async throws -> String {
    guard let blob = try await stored(id)?.blob else {
      throw DidNot("the row of \(id) is not locked")
    }
    return try NotesCrypto.unlockLockedNote(blob, password: "pw").text
  }

  /// The texts of the locked conflict copies, each opened with "pw".
  private func lockedCopyTexts() async throws -> [String] {
    try await storedRows().compactMap(\.blob).filter(\.isConflictCopy).map {
      try NotesCrypto.unlockLockedNote($0, password: "pw").text
    }.sorted()
  }

  /// Puts another device's text into the store's row of the locked note `id`, as a pull does.
  private func replaceTheRow(of id: String, with text: String, under password: Password = "pw")
    async throws -> LockedNote
  {
    let held = try #require(try await stored(id)?.blob)
    let blob = try NotesCrypto.sealLockedNote(
      text, key: NotesCrypto.makeLockedNoteKey(password: password))
    try #require(
      try await otherStore().rewrapLockedBlobs([BlobChange(id: id, expected: held, blob: blob)])
        .map(\.id) == [id])
    return blob
  }

  private func openLocked(_ model: AppModel, _ text: String) async throws -> String {
    let id = try await noted(model, text)
    try await locked(model, id: id)
    await model.openLockedNote(id: id)
    guard model.isOpen(id) else { throw DidNot("the locked note did not open") }
    return id
  }

  @Test
  func whatWasTypedIntoAnOpenLockedNoteBeforeLockWasPressedIsInItOnceItIsClosed() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    let release = holdTheActs(of: model)

    try type("secret, typed on", into: id, of: model)
    model.pressLock()
    #expect(
      model.lockPress == LockPress(noteID: id, isWorking: true),
      "the editor takes typing while the press waits")
    model.pressLock()
    release()
    await model.settled()
    #expect(!model.isOpen(id), "the press left the note open")
    #expect(model.lockPress == nil)
    #expect(model.detail == .lockedLook(LockedLine()))
    #expect(
      try await sealedText(id) == "secret, typed on", "the press dropped what was typed before it")
    await model.openLockedNote(id: id, password: "pw")
    #expect(model.detail?.text == "secret, typed on")
  }

  /// The editor is held by its first update after the press.
  @Test(arguments: [false, true])
  func aKeyThatReachesAnOpenLockedNoteBeforeThePressHoldsItsEditorIsInItOnceItIsClosed(
    noteIsLeft: Bool
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await openLocked(model, "secret")

    model.pressLock()
    try type("secret!", into: id, of: model)
    if noteIsLeft { model.select(other) }
    try await waitUntil("the press's end") { model.lockPress == nil }
    #expect(!model.isOpen(id))
    #expect(try await sealedText(id) == "secret!", "the close went before a key already typed")
  }

  @Test(arguments: [true, false])
  func whatWasTypedBeforeLockWasPressedIsSealedThoughItsWriteWaits(sessionHoldsPassword: Bool)
    async throws
  {
    defer { keychain.delete() }
    var model = try await launched()
    let id = try await noted(model, "secret")
    if !sessionHoldsPassword {
      model = try await relaunched()
      model.select(id)
      await model.settled()
    }
    let release = holdTheActs(of: model)

    try type("secret, typed on", into: id, of: model)
    model.pressLock()
    let sheet =
      sessionHoldsPassword ? nil : Task { await model.submitLockSheet(noteID: id, password: "pw") }
    try await waitUntil("the seal's turn asked for") { model.actsLeft == 3 }
    release()
    await sheet?.value
    try await waitUntil("the seal") { try await stored(id)?.isLocked == true }
    await model.settled()
    #expect(
      try await sealedText(id) == "secret, typed on", "the seal dropped what was typed before it")
  }

  enum LockOfTypedText: CaseIterable {
    case pressedAfterTheKey
    case pressedBeforeTheKeyThatStillReachedTheEditor
    case pressedAfterTheKeyWithThePasswordAskedFor
  }

  /// A Lock press on a note into which "Ax" is typed, and another device's lock of it pulled before the edit's turn: the
  /// answered act lets the edit and the press go on.
  private func pressLockAsAnotherDevicesLockArrives(
    _ press: LockOfTypedText = .pressedAfterTheKey
  ) async throws -> (model: AppModel, id: String, lockedElsewhere: LockedNote, release: () -> Void)
  {
    var model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    if press == .pressedAfterTheKeyWithThePasswordAskedFor {
      model = try await relaunched()
      model.select(id)
      await model.settled()
    }
    let blob = try await lockElsewhere(id, "from elsewhere")
    let release = holdTheActs(of: model)
    switch press {
    case .pressedAfterTheKey:
      try type("Ax", into: id, of: model)
      model.pressLock()
    case .pressedBeforeTheKeyThatStillReachedTheEditor:
      model.pressLock()
      try type("Ax", into: id, of: model)
    case .pressedAfterTheKeyWithThePasswordAskedFor:
      try type("Ax", into: id, of: model)
      model.pressLock()
      let asked = model
      Task { await asked.submitLockSheet(noteID: id, password: "pw") }
    }
    try await waitUntil("the seal's turn asked for") { model.actsLeft == 3 }
    await model.syncNow()
    try #require(model.selectedNote?.isLocked == true, "the sync did not bring the lock")
    return (model, id, blob, release)
  }

  @Test(arguments: LockOfTypedText.allCases)
  func aLockPressLocksTheCopyItsNotesTypingWentIntoAsAnotherDeviceHadLockedTheNote(
    _ press: LockOfTypedText
  ) async throws {
    defer { keychain.delete() }
    let (model, id, blob, release) = try await pressLockAsAnotherDevicesLockArrives(press)

    release()
    try await waitUntil("the press's end") { model.lockPress == nil && model.lockSheet == nil }
    await model.settled()
    #expect(try await stored(id)?.blob == blob, "the press replaced the other device's lock")
    let copy = try #require(try await storedRows().first { $0.id != id }, "nothing holds the text")
    #expect(copy.text == nil, "the text a lock was asked for stands in a plain note")
    #expect(try await sealedText(copy.id).hasSuffix("\n\nAx"))
    #expect(try await storedRows().count == 2)
    model.select(copy.id)
    await model.settled()
    #expect(model.detail == .lockedLook(LockedLine()))
  }

  enum SyncUnderTheOpenNote: CaseIterable {
    case behindARefusedEdit
    case beforeTheTurnOfAnEdit
    case beforeTheScreenShowsIt
    case beforeTheScreenShowsItOpenAgain
  }

  /// Another device's text, or its delete, pulled while the editor holds what stood before it. The note opens again by
  /// itself, as the session holds its password.
  @Test(arguments: SyncUnderTheOpenNote.allCases, [false, true])
  func whatIsTypedIntoAnOpenLockedNoteOverWhatASyncBroughtLeavesBothTexts(
    _ sync: SyncUnderTheOpenNote, isDeletedElsewhere: Bool
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    await model.syncNow()
    if sync == .behindARefusedEdit {
      try await refuseWrites()
      try await edit("secret, refused", into: id, of: model)
      try #require(model.noteStoreFailure == .couldNotEdit)
      try await allowWrites()
    }
    if isDeletedElsewhere {
      try await api.saveElsewhere(id, blob: nil)
    } else {
      _ = try await lockElsewhere(id, "from elsewhere")
    }
    let shown = model.editedNote
    var release: (() -> Void)?
    if sync == .beforeTheTurnOfAnEdit {
      release = holdTheActs(of: model)
      try type("typed on", into: id, of: model)
    }
    await model.syncNow()
    switch sync {
    case .behindARefusedEdit:
      await model.settled()
      if !isDeletedElsewhere {
        try await waitUntil("the open by itself") { model.isOpen(id) }
        try #require(model.detail == .copy(text: "secret, refused"))
      }
      model.editTyped(id: id, in: model.editedNote, from: "secret, refused", to: "typed on")
    case .beforeTheTurnOfAnEdit:
      release?()
    case .beforeTheScreenShowsIt:
      model.editTyped(id: id, in: shown, from: "secret", to: "typed on")
    case .beforeTheScreenShowsItOpenAgain:
      await model.settled()
      if !isDeletedElsewhere {
        try await waitUntil("the open by itself") { model.isOpen(id) }
      }
      model.editTyped(id: id, in: shown, from: "secret", to: "typed on")
    }
    await model.settled()

    #expect(try await sealedText(id) == "typed on")
    #expect(try await lockedCopyTexts() == (isDeletedElsewhere ? [] : ["from elsewhere"]))
    #expect(copiedTexts(model) == [], "a text of a locked note is in a plain one")
    #expect(model.noteStoreFailure == nil)
    await model.syncNow()
    #expect(
      try NotesCrypto.unlockLockedNote(
        try #require(try await uploadedLock(id)), password: "pw"
      ).text == "typed on")
  }

  /// The refused text of the plain note is shown over the lock that a sync brought: by the next key it is an open locked
  /// note that is typed into.
  @Test
  func whatIsTypedOnOverARefusedEditOfANoteAnotherDeviceLockedIsSealedAndTheirsInALockedCopy()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    try await refuseWrites()
    try await edit("Ax", into: id, of: model)
    try await allowWrites()
    _ = try await lockElsewhere(id, "from elsewhere")
    await model.syncNow()
    try await waitUntil("the open by itself") { model.isOpen(id) }
    try #require(model.detail == .copy(text: "Ax"), "the refused text went with the lock")

    try await edit("Axy", into: id, of: model)
    #expect(try await sealedText(id) == "Axy")
    #expect(try await lockedCopyTexts() == ["from elsewhere"])
    #expect(copiedTexts(model) == [], "what was typed into the open locked note is in a plain one")
    #expect(model.noteStoreFailure == nil)
  }

  enum RefusedOverTheOpenNote: CaseIterable {
    case typedIntoThePlainNote
    case typedIntoTheLockedNoteBeforeTheScreenShowsItOpenAgain
  }

  /// The store refuses an edit only once the note has opened over another device's text: the refused text is shown over
  /// that one, and was typed over the one before.
  @Test(arguments: RefusedOverTheOpenNote.allCases)
  func whatIsTypedOnOverAnEditRefusedAfterTheNoteOpenedLeavesTheOtherDevicesTextInALockedCopy(
    _ refused: RefusedOverTheOpenNote
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id =
      refused == .typedIntoThePlainNote
      ? try await noted(model, "A") : try await openLocked(model, "A")
    await model.syncNow()
    _ = try await lockElsewhere(id, "from elsewhere")
    let shown = model.editedNote
    let release = refused == .typedIntoThePlainNote ? holdTheActs(of: model) : {}
    await model.syncNow()
    if refused == .typedIntoThePlainNote {
      try await waitUntil("the open's turn asked for") { model.actsLeft == 3 }
    } else {
      await model.settled()
      try await waitUntil("the open again") { model.detail == .copy(text: "from elsewhere") }
    }
    let releaseTheEdit = holdTheActs(of: model)
    // The key reaches the editor of what stood before the open, whose turn comes first
    model.editTyped(id: id, in: shown, from: "A", to: "Ax")
    release()
    try await waitUntil("the open by itself") { model.isOpen(id) }
    try await refuseWrites()
    releaseTheEdit()
    await model.settled()
    try #require(model.detail == .copy(text: "Ax"), "the refused text is not shown")
    try await allowWrites()

    try await edit("Axy", into: id, of: model)
    #expect(try await sealedText(id) == "Axy")
    #expect(try await lockedCopyTexts() == ["from elsewhere"], "the other device's text is gone")
    #expect(copiedTexts(model) == [])
  }

  @Test
  func aNoteLeftWithARefusedEditIsTypedIntoFromWhatItShowsToOneWhoComesBack() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    await model.syncNow()
    try await refuseWrites()
    try await edit("secret, refused", into: id, of: model)
    try await allowWrites()
    _ = try await lockElsewhere(id, "from elsewhere")
    await model.syncNow()
    await model.settled()
    try await waitUntil("the open by itself") { model.isOpen(id) }
    model.select(nil)
    await model.settled()
    model.select(id)
    await model.settled()
    try #require(model.detail == .copy(text: "from elsewhere"))

    try await edit("from elsewhere, and on", into: id, of: model)
    #expect(try await sealedText(id) == "from elsewhere, and on")
    #expect(try await storedRows().count == 1, "a copy of the very text that was typed on")
  }

  /// A lock in a form that a later build makes. No password opens it here.
  private func laterLock() -> LockedNote {
    LockedNote(bytes: Data([0x05] + (0..<200).map { UInt8($0) }))
  }

  /// The locked note that the editor shows, open with "old", as a sync that goes on has put a newer build's lock in its row.
  private struct OpenUnderASync {
    let id: String
    let lock: LockedNote
    /// The editor on the screen, which a key can reach before the next update takes it away.
    let editor: EditedNote
    let sync: Task<Void, Never>
  }

  /// The sync's first run wrote the lock and leaves a conflict copy of another note, so a second follows, which is held at
  /// its page.
  private func openUnderASyncThatGoesOn(_ model: AppModel) async throws -> OpenUnderASync {
    let other = try await noted(model, "other")
    let id = try await openLocked(model, "old")
    await model.syncNow()
    let lock = laterLock()
    try await api.saveElsewhere(id, lock: lock)
    let masterKey = try #require(try await keychain.masterKey())
    try await api.saveElsewhere(
      other, blob: NotesCrypto.encryptNote("other, elsewhere", id: other, key: masterKey))
    try await editInTheStore(other, from: "other", to: "other, here")
    await line.holdChangesRead(after: 1)
    let sync = Task { await model.syncNow() }
    try await waitUntil("the sync's second run at its page") { await line.heldChangesCount == 1 }
    try #require(try await stored(id)?.blob == lock, "the first run did not bring the lock")
    try #require(model.detail == .copy(text: "old"))
    return OpenUnderASync(id: id, lock: lock, editor: model.editedNote, sync: sync)
  }

  /// The texts of the locked conflict copies, each with the id of its note, opened with `password`.
  private func lockedCopies(under password: Password) async throws -> [(id: String, text: String)] {
    try await storedRows().compactMap { note in
      guard let blob = note.blob, blob.isConflictCopy else { return nil }
      return (note.id, try NotesCrypto.unlockLockedNote(blob, password: password).text)
    }
  }

  @Test
  func whatIsTypedOverANewerBuildsLockWhileASyncGoesOnIsKeptWholeAndTypedOnInTheCopy() async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let open = try await openUnderASyncThatGoesOn(model)

    try await edit("old typed", into: open.id, of: model)
    #expect(model.detail?.text == nil, "the editor shows a text that no store holds")
    // As the person would, into whatever the screen has
    if let shown = model.detail?.text {
      try await edit(shown + ", and on", into: open.id, of: model)
    }
    #expect(try await lockedCopyTexts() == ["old typed"], "what was typed was written over")

    // This key reached the editor before the update that takes it away
    model.editTyped(id: open.id, in: open.editor, from: "old typed", to: "old typed on")
    await model.settled()
    let copies = try await lockedCopies(under: "pw")
    #expect(copies.map(\.text) == ["old typed on"])
    try await waitUntil("the sentence of a lock that this build cannot read") {
      model.detail?.lockedLine?.failure == .unlockNoteUnreadable
    }

    let copy = try #require(copies.first).id
    model.select(copy)
    try await waitUntil("the open of the copy by itself") {
      model.detail == .copy(text: "old typed on")
    }
    try await edit("old typed on, further", into: copy, of: model)
    #expect(model.detail == .copy(text: "old typed on, further"))
    await line.releaseHeldChanges()
    await open.sync.value
    await model.settled()
    #expect(try await lockedCopyTexts() == ["old typed on, further"])
    #expect(try await stored(open.id)?.blob == open.lock)
    #expect(!copiedTexts(model).contains { $0.contains("old") }, "it stands in a plain note")
  }

  /// The copy was opened, and left open, before a key that was typed into the note reached the store.
  @Test
  func aCopyThatIsOpenAsAnotherKeyOfItsNoteGoesIntoItShowsThatKeyToo() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let open = try await openUnderASyncThatGoesOn(model)
    try await edit("old typed", into: open.id, of: model)
    let copy = try #require(try await lockedCopies(under: "pw").first).id
    model.select(copy)
    try await waitUntil("the open of the copy by itself") {
      model.detail == .copy(text: "old typed")
    }

    model.editTyped(id: open.id, in: open.editor, from: "old typed", to: "old typed on")
    await model.settled()
    try await waitUntil("the copy open with the last key") {
      model.detail == .copy(text: "old typed on")
    }
    await line.releaseHeldChanges()
    await open.sync.value
    await model.settled()
    #expect(try await lockedCopyTexts() == ["old typed on"])
  }

  /// The refused text stands in the editor over the note that another device made plain, and is a locked note's still.
  @Test
  func whatWentOnInALockedCopyIsStoredInNoPlainNoteThoughItsNoteIsPlainByTheNextKey() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let open = try await openUnderASyncThatGoesOn(model)
    try await edit("old typed", into: open.id, of: model)
    try await refuseWrites()
    model.editTyped(id: open.id, in: open.editor, from: "old typed", to: "old typed on")
    await model.settled()
    try await allowWrites()
    await line.releaseHeldChanges()
    await open.sync.value
    await model.settled()
    let masterKey = try #require(try await keychain.masterKey())
    try await api.saveElsewhere(
      open.id, blob: NotesCrypto.encryptNote("plain", id: open.id, key: masterKey))
    await model.syncNow()
    await model.settled()
    try #require(model.detail == .plain(text: "old typed on"))
    try #require(model.noteStoreFailure == .couldNotEdit)

    try await edit("old typed on, further", into: open.id, of: model)
    await model.syncNow()
    #expect(try await sealedText(open.id) == "old typed on, further")
    #expect(try await uploadedLock(open.id) != nil, "the server has it as a plain note's")
    #expect(
      try await storedRows().compactMap(\.text).filter { $0.contains("typed") } == [],
      "what was typed into a locked note is in a plain one")
  }

  enum KeyAfterTheChange: CaseIterable {
    case theFirst, behindOneThatMadeTheCopy
  }

  /// A change moves the notes whose locks the old password opens, and not the key of an editor over another lock.
  @Test(arguments: KeyAfterTheChange.allCases)
  func whatIsTypedOverANewerBuildsLockAfterAPasswordChangeIsNamedWhereTheOldPasswordOpensIt(
    _ key: KeyAfterTheChange
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let open = try await openUnderASyncThatGoesOn(model)
    if key == .behindOneThatMadeTheCopy { try await edit("old typed", into: open.id, of: model) }
    #expect(await change(model, current: "pw", new: "pw2"))
    let note = try #require(try await stored(open.id))
    try #require(model.attentionLine == .leftNotes(LeftNotes(ofALaterForm: [note.updatedAt])))

    let shown = key == .theFirst ? "old" : "old typed"
    model.editTyped(id: open.id, in: open.editor, from: shown, to: "typed after the change")
    await model.settled()
    let under = try await storedRows().filter { row in
      guard let blob = row.blob else { return false }
      return (try? NotesCrypto.unlockLockedNote(blob, password: "pw").text)
        == "typed after the change"
    }
    let left = try #require(under.first, "it is under the new password: nothing is to be named")
    try await waitUntil("the name of the copy that the old password opens") {
      model.attentionLine
        == .leftNotes(
          LeftNotes(ofAKnownForm: [left.updatedAt], ofALaterForm: [note.updatedAt]))
    }
    await line.releaseHeldChanges()
    await open.sync.value
  }

  /// The store took the second of two edits of the plain note into its copy, as the note was open over another device's text.
  @Test
  func whatIsTypedIntoANoteThatOpenedUnderItsPlainTypingIsNoEditOverThatTyping() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    _ = try await lockElsewhere(id, "from elsewhere")
    let shown = model.editedNote
    let release = holdTheActs(of: model)
    await model.syncNow()
    try await waitUntil("the open's turn asked for") { model.actsLeft == 3 }
    let releaseTheEdits = holdTheActs(of: model)
    model.editTyped(id: id, in: shown, from: "A", to: "Ax")
    model.editTyped(id: id, in: shown, from: "Ax", to: "Axy")
    release()
    try await waitUntil("the open by itself") { model.isOpen(id) }
    try await exec(
      "CREATE TRIGGER refuse_first BEFORE INSERT ON notes WHEN NEW.text LIKE '%Ax' BEGIN SELECT RAISE(ABORT, 'refused'); END"
    )
    releaseTheEdits()
    await model.settled()
    try #require(copiedTexts(model) == ["Axy"])
    try #require(model.detail == .copy(text: "from elsewhere"))

    try await edit("from elsewhere!", into: id, of: model)
    #expect(try await sealedText(id) == "from elsewhere!")
    #expect(try await lockedCopyTexts() == [], "a copy of the very text that was typed on")
  }

  enum EditInPlace: CaseIterable {
    case behindAnother
    case behindARefusedOne
    case behindTheNotesOwnPush
    case asASyncEnds
  }

  @Test(arguments: EditInPlace.allCases)
  func anEditOfAnOpenLockedNoteOverWhatThisDeviceWroteMakesNoCopy(_ edit: EditInPlace) async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    await model.syncNow()
    switch edit {
    case .behindAnother:
      let release = holdTheActs(of: model)
      try type("secret, typed", into: id, of: model)
      try type("secret, typed on", into: id, of: model)
      release()
    case .behindARefusedOne:
      try await refuseWrites()
      try await self.edit("secret, typed", into: id, of: model)
      try await allowWrites()
      try type("secret, typed on", into: id, of: model)
    case .behindTheNotesOwnPush:
      try await self.edit("secret, typed", into: id, of: model)
      await model.syncNow()
      try type("secret, typed on", into: id, of: model)
    case .asASyncEnds:
      let release = holdTheActs(of: model)
      try type("secret, typed on", into: id, of: model)
      await model.syncNow()
      release()
    }
    await model.settled()
    #expect(model.detail == .copy(text: "secret, typed on"), "the copy closed under the editor")
    #expect(try await sealedText(id) == "secret, typed on")
    #expect(try await storedRows().count == 1)
  }

  @Test
  func aLockPressOnANoteAnotherDeviceLockedLeavesTheSentenceOfARefusedEdit() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    _ = try await lockElsewhere(id, "from elsewhere")
    try await refuseWrites()
    try await edit("Ax", into: id, of: model)
    try await allowWrites()
    await line.holdNextKeyringRead()
    model.pressLock()
    try await waitUntil("the press at its read of the record") { await line.heldReadCount == 1 }
    await model.syncNow()
    try #require(model.selectedNote?.isLocked == true, "the sync did not bring the lock")

    await line.releaseHeldRead()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    await model.settled()
    #expect(model.lockPress == nil, "the press hides that the change was not saved")
    #expect(model.noteStoreFailure == .couldNotEdit)
    #expect(try await storedRows().count == 1)
  }

  /// Where the push that carries what was typed meets another device's lock, against the Lock press on the note.
  enum PushOfTypedText: CaseIterable {
    case answeredWhileTheSheetIsUp
    case answeredBeforeTheSealOfAPressWithTheSessionsPassword
  }

  @Test(arguments: PushOfTypedText.allCases)
  func aLockPressOnANoteAnotherDeviceLockedLocksTheCopyThatAPushMadeOfWhatWasTyped(
    _ push: PushOfTypedText
  ) async throws {
    defer { keychain.delete() }
    var model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    if push == .answeredWhileTheSheetIsUp {
      model = try await relaunched()
      model.select(id)
      await model.settled()
    }
    let blob = try await lockElsewhere(id, "from elsewhere")
    try await edit("Ax, private", into: id, of: model)
    let log = SystemLog(of: "store")

    switch push {
    case .answeredWhileTheSheetIsUp:
      model.pressLock()
      try #require(model.lockSheet == LockSheet(noteID: id))
      await model.syncNow()
      await model.submitLockSheet(noteID: id, password: "pw")
    case .answeredBeforeTheSealOfAPressWithTheSessionsPassword:
      await line.holdNextKeyringRead()
      model.pressLock()
      try await waitUntil("the press at its read of the record") { await line.heldReadCount == 1 }
      await model.syncNow()
      await line.releaseHeldRead()
      try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    }
    await model.settled()

    #expect(copiedTexts(model) == [], "what the person asked to lock stands in a plain note")
    let copy = try #require(try await storedRows().first { $0.id != id }, "the push made no copy")
    #expect(try await sealedText(copy.id).hasSuffix("\n\nAx, private"))
    #expect(try await stored(id)?.blob == blob)
    #expect(model.lockSheet == nil)
    #expect(model.lockPress == nil)
    let isOfThePress = { (line: String) in
      line.contains(id) && line.contains(copy.id) && line.contains("is locked")
    }
    let said = try await log.lines(with: "the press's line", where: isOfThePress)
    #expect(said.filter(isOfThePress).count == 1)
    #expect(!said.contains { $0.contains("private") }, "the log holds what was typed")
  }

  enum StoreOfTheFirstEdit: CaseIterable {
    case beforeThePress
    case beforeThePressAndNotListed
    case afterThePress
  }

  @Test(arguments: StoreOfTheFirstEdit.allCases)
  func aPushAndTheEditAfterItKeepOneCopyWhichALockPressLocks(
    _ stored: StoreOfTheFirstEdit
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "A")
    await model.syncNow()
    _ = try await lockElsewhere(id, "from elsewhere")
    if stored == .beforeThePressAndNotListed {
      try await refuseReadsOfTheListOnceWritten(id, spoiling: other)
    }
    if stored != .afterThePress { try await edit("Ax", into: id, of: model) }
    try #require(model.selectedNote?.isWaiting == (stored == .beforeThePress))
    await line.holdNextKeyringRead()
    model.pressLock()
    try await waitUntil("the press at its read of the record") { await line.heldReadCount == 1 }
    if stored == .beforeThePressAndNotListed { try await readTheListAgain(spoiled: other) }
    if stored == .afterThePress { try await edit("Ax", into: id, of: model) }
    let release = holdTheActs(of: model)
    try type("Axy", into: id, of: model)
    await line.releaseHeldRead()
    try await waitUntil("the seal's turn asked for") { model.actsLeft == 3 }
    await model.syncNow()
    try #require(model.selectedNote?.isLocked == true, "the sync did not bring the lock")

    release()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    await model.settled()
    #expect(copiedTexts(model) == [], "what the person asked to lock stands in a plain note")
    let copies = try await storedRows().filter { $0.id != id && $0.id != other }
    #expect(copies.count == 1, "one spell of typing has \(copies.count) copies")
    #expect(try await sealedText(try #require(copies.first).id).hasSuffix("\n\nAxy"))
    #expect(model.lockPress == nil)
  }

  @Test(arguments: [true, false])
  func aLockPressOnANoteAnotherDeviceLockedSaysNothingWhereNothingWasTypedHere(
    sessionHoldsPassword: Bool
  ) async throws {
    defer { keychain.delete() }
    var model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    if !sessionHoldsPassword {
      model = try await relaunched()
      model.select(id)
      await model.settled()
    }
    _ = try await lockElsewhere(id, "from elsewhere")
    if sessionHoldsPassword { await line.holdNextKeyringRead() }
    model.pressLock()
    if sessionHoldsPassword {
      try await waitUntil("the press at its read of the record") { await line.heldReadCount == 1 }
    }
    await model.syncNow()
    try #require(model.selectedNote?.isLocked == true, "the sync did not bring the lock")

    if sessionHoldsPassword {
      await line.releaseHeldRead()
      try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    } else {
      await model.submitLockSheet(noteID: id, password: "pw")
    }
    await model.settled()
    #expect(model.lockSheet == nil)
    #expect(model.lockPress == nil, "the press tells of a copy of a text nobody typed")
    #expect(copiedTexts(model) == [])
  }

  enum PressOnANoteLockedElsewhere: CaseIterable {
    case withNothingTyped
    case withSomethingTyped
    case thatCannotLockWhatWasTyped
  }

  /// The other device locked it under the very password that this session holds, which opens a note that is selected.
  @Test(arguments: PressOnANoteLockedElsewhere.allCases)
  func aNoteThatALockPressFindsLockedByAnotherDeviceStaysLockedUntilItsUnlock(
    press: PressOnANoteLockedElsewhere
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    await model.syncNow()
    let elsewhere = try NotesCrypto.sealLockedNote(
      "from elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in elsewhere }.isSealed)
    if press == .thatCannotLockWhatWasTyped { try await refuseSeals() }
    // The read of the list behind the edit would show the lock before the press
    let release = holdTheActs(of: model)
    if press != .withNothingTyped { try type("secret, typed on", into: id, of: model) }
    model.pressLock()
    release()

    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    let sentence: Message? =
      press == .thatCannotLockWhatWasTyped ? .lockedElsewhereFirst : nil
    for moment in ["the press", "a sync"] {
      await model.settled()
      try await waitUntil("the end of what runs beside the acts") { model.besideTheActsLeft == 0 }
      #expect(model.detail == .lockedLook(LockedLine()), "after \(moment)")
      #expect(!model.isOpen(id), "\(moment) left an editor over the note")
      #expect(model.lockPress?.failure == sentence)
      await model.syncNow()
    }
    #expect(try await stored(id)?.blob == elsewhere)
    await model.settled()
    await model.openLockedNote(id: id)
    #expect(model.detail == .copy(text: "from elsewhere"))
  }

  @Test
  func aLockPressThatCannotLockTheCopyItsNotesTypingWentIntoSaysThatItStaysPlain() async throws {
    defer { keychain.delete() }
    let (model, id, blob, release) = try await pressLockAsAnotherDevicesLockArrives()
    try await refuseSeals()

    release()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(model.lockPress == LockPress(noteID: id, failure: .lockedElsewhereFirst))
    #expect(try await stored(id)?.blob == blob)
    #expect(copiedTexts(model) == ["Ax"])
  }

  /// The press failed before its seal, and the note that it can be tried on again is locked by then.
  @Test
  func aLockPressThatCannotReachTheServerOverAnotherDevicesLockSaysThatWhatWasTypedStaysPlain()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    _ = try await lockElsewhere(id, "from elsewhere")
    try await edit("Ax", into: id, of: model)
    await line.holdNextKeyringRead()
    model.pressLock()
    try await waitUntil("the press at its read of the record") { await line.heldReadCount == 1 }
    await model.syncNow()
    try #require(model.selectedNote?.isLocked == true, "the sync did not bring the lock")
    await line.set(.keyringReadsFail)

    await line.releaseHeldRead()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(model.lockPress == LockPress(noteID: id, failure: .lockedElsewhereFirst))
    #expect(copiedTexts(model) == ["Ax"])
    // The sentence tells of the other device's lock, which the delete then takes
    await delete(try #require(model.selectedNote), of: model)
    #expect(try await stored(id) == nil)
    #expect(model.attentionLine == .undoOffer)
  }

  /// The edit that makes the plain copy still waits for its turn as the press comes to its end.
  @Test
  func aLockPressThatFailsBeforeTheEditOverAnotherDevicesLockIsWrittenSaysWhereTheTextStands()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    let elsewhere = try NotesCrypto.sealLockedNote(
      "from elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    let release = holdTheActs(of: model)
    try type("Ax", into: id, of: model)
    try #require(
      try await otherStore().sealPlainNote(id: id, now: 1) { _ in elsewhere }.isSealed)
    await line.set(.keyringReadsFail)
    model.pressLock()
    try await waitUntil("the press's turn behind the edit") { model.actsLeft == 3 }

    release()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(model.lockPress == LockPress(noteID: id, failure: .lockedElsewhereFirst))
    #expect(copiedTexts(model) == ["Ax"])
  }

  @Test
  func aLockSheetThatCannotReachTheServerOverAnotherDevicesLockSaysSoAndLocksTheCopyAtTheNextTry()
    async throws
  {
    defer { keychain.delete() }
    _ = try await noted(try await launched(), "other")
    let model = try await relaunched()
    let id = try await noted(model, "A")
    await model.syncNow()
    _ = try await lockElsewhere(id, "from elsewhere")
    try await edit("Ax", into: id, of: model)
    model.pressLock()
    try #require(model.lockSheet == LockSheet(noteID: id))
    await model.syncNow()
    try #require(copiedTexts(model) == ["Ax"], "the sync made no copy")
    await line.set(.keyringReadsFail)

    await model.submitLockSheet(noteID: id, password: "pw")
    #expect(model.lockSheet == LockSheet(noteID: id, failure: .noConnectionToLock))
    await line.set(.none)
    await model.submitLockSheet(noteID: id, password: "pw")
    #expect(model.lockSheet == nil)
    #expect(copiedTexts(model) == [], "the copy stays plain")
  }

  /// The sheet of a note that no other device locked is cancelled with nothing said.
  @Test(arguments: [false, true])
  func aLockSheetCancelledAfterAFailedTrySaysWhereTheTextStandsOverAnotherDevicesLock(
    isLockedElsewhere: Bool
  ) async throws {
    defer { keychain.delete() }
    _ = try await noted(try await launched(), "other")
    let model = try await relaunched()
    let id = try await noted(model, "A")
    await model.syncNow()
    if isLockedElsewhere { _ = try await lockElsewhere(id, "from elsewhere") }
    try await edit("Ax", into: id, of: model)
    model.pressLock()
    try #require(model.lockSheet == LockSheet(noteID: id))
    await model.syncNow()
    try #require(model.selectedNote?.isLocked == isLockedElsewhere)
    await line.set(.keyringReadsFail)
    await model.submitLockSheet(noteID: id, password: "pw")
    try #require(model.lockSheet == LockSheet(noteID: id, failure: .noConnectionToLock))

    model.lockSheetDismissed()
    #expect(model.lockSheet == nil)
    await model.settled()
    #expect(
      model.lockPress
        == (isLockedElsewhere ? LockPress(noteID: id, failure: .lockedElsewhereFirst) : nil))
    #expect(try await storedRows().contains { $0.text?.hasSuffix("Ax") == true })
  }

  /// A sync that finds the notes on the server again ends the sentence of the try, and the sheet stands without one.
  @Test
  func aLockSheetWhoseSentenceASyncEndedStillSaysWhereTheTextStandsAsItIsCancelled() async throws {
    defer { keychain.delete() }
    _ = try await noted(try await launched(), "other")
    let model = try await relaunched()
    let id = try await noted(model, "A")
    await model.syncNow()
    _ = try await lockElsewhere(id, "from elsewhere")
    try await edit("Ax", into: id, of: model)
    model.pressLock()
    await model.syncNow()
    let server = await api.copy()
    try await open(.emptied)
    await model.submitLockSheet(noteID: id, password: "pw")
    try #require(model.lockSheet?.failure == .serverWithoutTheNotes)
    try await api.restore(server)
    await model.syncNow()
    try #require(model.lockSheet != nil)
    try #require(model.lockSheet?.failure == nil)

    model.lockSheetDismissed()
    await model.settled()
    #expect(model.lockPress == LockPress(noteID: id, failure: .lockedElsewhereFirst))
  }

  @Test
  func aLockSheetThatCannotLockTheCopyItsNotesTypingWentIntoLocksItAtTheNextTry() async throws {
    defer { keychain.delete() }
    let (model, id, _, release) = try await pressLockAsAnotherDevicesLockArrives(
      .pressedAfterTheKeyWithThePasswordAskedFor)
    try await refuseSeals()
    release()
    try await waitUntil("the sheet's sentence") {
      model.lockSheet == LockSheet(noteID: id, failure: .couldNotLock)
    }
    try #require(copiedTexts(model) == ["Ax"])

    try await exec("DROP TRIGGER refuse_seal")
    await model.submitLockSheet(noteID: id, password: "pw")
    #expect(model.lockSheet == nil)
    #expect(model.lockPress == nil)
    #expect(copiedTexts(model) == [], "the copy stays plain")
  }

  private func refuseSeals() async throws {
    try await exec(
      "CREATE TRIGGER refuse_seal BEFORE UPDATE ON notes WHEN OLD.blob IS NULL AND NEW.blob IS NOT NULL "
        + "BEGIN SELECT RAISE(ABORT, 'refused'); END")
  }

  @Test
  func aLockPressAfterAnEditTheStoreRefusedClosesTheNoteAndTheSentenceStands() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    try await refuseWrites()
    try type("secret, refused", into: id, of: model)

    model.pressLock()
    await model.settled()
    #expect(!model.isOpen(id), "an edit the store refused kept the note open")
    #expect(model.detail == .lockedLook(LockedLine()))
    #expect(model.noteStoreFailure == .couldNotEdit, "nothing says that the change was not saved")
    #expect(try await sealedText(id) == "secret")
  }

  @Test
  func whatIsTypedOnOverARefusedEditOnceItsNoteWasLockedAndOpenedIsSealedIntoTheNote() async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    try await refuseWrites()
    try await edit("Ax", into: id, of: model)
    try #require(model.noteStoreFailure == .couldNotEdit)
    try await allowWrites()
    try await locked(model, id: id)
    try #require(try await sealedText(id) == "A")
    await model.openLockedNote(id: id)
    try #require(model.detail == .copy(text: "Ax"), "the refused text went with the lock")

    try await edit("Axy", into: id, of: model)
    #expect(try await sealedText(id) == "Axy")
    #expect(copiedTexts(model) == [], "what was typed into the open locked note is in a plain one")
    #expect(model.noteStoreFailure == nil)
    try await edit("Axyz", into: id, of: model)
    #expect(try await sealedText(id) == "Axyz")
    #expect(try await lockedCopyTexts() == [], "a copy of the text that this device locked")
  }

  enum RowOfAnOpenNote: CaseIterable {
    case isPlain
    case isGone
    case isDeletedOnThisDevice
  }

  @Test(arguments: RowOfAnOpenNote.allCases)
  func anEditOfAnOpenLockedNoteIsSealedIntoItWhateverItsRowHoldsButADeleteOfThisDevice(
    _ row: RowOfAnOpenNote
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    await model.syncNow()
    // A sync leaves an act behind it, which closes a copy whose row has moved
    await model.settled()
    switch row {
    case .isPlain:
      try await exec("UPDATE notes SET blob = NULL, text = 'plain' WHERE id = '\(id)'")
    case .isGone:
      try await exec("DELETE FROM notes WHERE id = '\(id)'")
    case .isDeletedOnThisDevice:
      let releaseTheDelete = holdTheActs(of: model)
      let note = try #require(model.selectedNote)
      model.pressDelete(note)
      try type("private word", into: id, of: model)
      releaseTheDelete()
    }
    let log = SystemLog(of: "store")
    if row != .isDeletedOnThisDevice { try type("private word", into: id, of: model) }
    await model.settled()

    guard row != .isDeletedOnThisDevice else {
      #expect(try await stored(id) == nil, "the edit undid the person's delete")
      let said = try await log.lines(with: "the edit's line") {
        $0.contains("an edit of note \(id) was not written: the note was deleted")
      }
      #expect(!said.contains { $0.contains("private word") })
      return
    }
    #expect(try await !log.linesSoFar().contains { $0.contains("private word") })
    #expect(try await sealedText(id) == "private word")
    #expect(model.detail == .copy(text: "private word"))
    #expect(copiedTexts(model) == (row == .isPlain ? ["plain"] : []))
    #expect(try await lockedCopyTexts() == [])
  }

  /// The third place that loses such an edit, the write of one into a note deleted here, is held above.
  @Test(arguments: [false, true])
  func anEditOfAnOpenLockedNoteThatTheStoreRefusedHasItsLineInTheLogAndOnceMoreWhereADeleteEndsIt(
    isDeleted: Bool
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    let log = SystemLog(of: "store")
    try await refuseWrites()
    try await edit("private word", into: id, of: model)
    try await allowWrites()
    var why = "the store refused it: "
    if isDeleted {
      _ = try await replaceTheRow(of: id, with: "from elsewhere")
      await delete(try #require(model.selectedNote), of: model)
      try #require(model.attentionLine == .changedBeforeDelete, "the delete took the note")
      why = "the store had refused it, and its note was then to be deleted"
    }
    let said = try await log.lines(with: "the edit's line") {
      $0.hasPrefix("an edit of note \(id) was not written: \(why)")
    }
    #expect(!said.contains { $0.contains("private word") })
  }

  /// The written edit's typing stands still at the delete, as the read of the list behind it was refused.
  @Test(arguments: [false, true])
  func aDeleteThatLeavesItsNoteLogsTheEditBeforeItAsNotWrittenWhereTheStoreRefusedItAlone(
    isWritten: Bool
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "A")
    let log = SystemLog(of: "store")
    if isWritten {
      try await refuseReadsOfTheListOnceWritten(id, spoiling: other)
      try await edit("Ab", into: id, of: model)
      try #require(model.noteStoreFailure == .couldNotRead, "a read of the list landed")
      try await exec("DROP TRIGGER spoil")
    } else {
      try await refuseWrites()
      try await edit("Ab", into: id, of: model)
      try await allowWrites()
    }
    try await editInTheStore(id, from: isWritten ? "Ab" : "A", to: "from elsewhere")

    await delete(try #require(model.selectedNote), of: model)
    try #require(model.attentionLine == .changedBeforeDelete, "the delete took the note")
    let isSaid = try await log.linesSoFar().contains {
      $0
        == "an edit of note \(id) was not written: the store had refused it, and its note was then to be deleted"
    }
    #expect(isSaid == !isWritten)
  }

  @Test
  func aLockPressBehindAnEditThatFindsTheRowMovedClosesTheNoteWithBothTextsLocked() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    _ = try await replaceTheRow(of: id, with: "from elsewhere")

    try type("secret, typed on", into: id, of: model)
    model.pressLock()
    await model.settled()
    #expect(
      model.detail == .lockedLook(LockedLine()), "the note opens by itself under its Lock press")
    #expect(try await sealedText(id) == "secret, typed on")
    #expect(try await lockedCopyTexts() == ["from elsewhere"])
  }

  /// An editor whose input method still composes, as the Mac's: it hands the words over only when it is asked, and holds
  /// none then until more are begun.
  private final class Composing: ComposingEditor {
    /// Hands over the words being composed; nil while there are none.
    var words: (() -> Void)?

    init(words: (() -> Void)? = nil) {
      self.words = words
    }

    func finishComposing() {
      let handOver = words
      words = nil
      handOver?()
    }
  }

  enum Leaving: CaseIterable {
    case theNote
    case theEditorForThePreview
  }

  @Test(arguments: Leaving.allCases)
  func whatTakesTheEditorAwayAsksForTheWordsStillBeingComposed(by leaving: Leaving) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "typed")
    let editor = Composing {
      model.editTyped(id: id, in: .plain, from: "typed", to: "typed 注音")
    }
    model.editor = editor

    switch leaving {
    case .theNote:
      model.select(other)
    case .theEditorForThePreview:
      model.showsPreview = true
      #expect(model.detail?.text == "typed 注音")
    }
    await model.settled()
    #expect(try await stored(id)?.text == "typed 注音", "the words went with the editor")
    withExtendedLifetime(editor) {}
  }

  @Test
  func aDeleteOfTheOpenNoteAsksForTheWordsStillBeingComposedAndItsUndoBringsThemBack() async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "typed")
    let editor = Composing {
      model.editTyped(id: id, in: .plain, from: "typed", to: "typed 注音")
    }
    model.editor = editor

    model.pressDelete(try #require(model.notes.first { $0.id == other }))
    await model.settled()
    #expect(editor.words != nil, "a delete of another note broke off the composing")
    model.pressDelete(try #require(model.selectedNote))
    await model.settled()
    try #require(model.notes.isEmpty)
    model.undoDelete()
    await model.settled()
    #expect(model.notes.map(\.text) == ["typed 注音"], "the undo brought the note without the words")
  }

  enum EditorTakenBySync: CaseIterable {
    case byAnotherDevicesLock
    case byAnotherDevicesDelete
    case byTheCloseOfTheOpenCopy
  }

  @Test(arguments: EditorTakenBySync.allCases)
  func aSyncThatTakesTheEditorAwayAsksForTheWordsStillBeingComposedAndNoOtherSyncDoes(
    _ taken: EditorTakenBySync
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let isOpenLockedNote = taken == .byTheCloseOfTheOpenCopy
    let id = isOpenLockedNote ? try await openLocked(model, "A") : try await noted(model, "A")
    await model.syncNow()
    let editor = Composing {
      model.editTyped(
        id: id, in: model.editedNote, from: "A", to: "A 注音")
    }
    model.editor = editor
    let key = try #require(try await keychain.masterKey())
    try await api.saveElsewhere(
      other, blob: NotesCrypto.encryptNote("other, phone", id: other, key: key), updatedAt: 1)
    if isOpenLockedNote {
      try await api.saveElsewhere(
        id, lock: try #require(try await stored(id)?.blob), updatedAt: millisecondsSince1970())
    } else {
      try await api.saveElsewhere(
        id, blob: NotesCrypto.encryptNote("A", id: id, key: key),
        updatedAt: millisecondsSince1970())
    }
    await model.syncNow()
    try #require(try await stored(other)?.text == "other, phone")
    #expect(editor.words != nil, "a sync that leaves the editor in place broke off the composing")

    if taken == .byAnotherDevicesDelete {
      try await api.saveElsewhere(id, blob: nil)
    } else {
      _ = try await lockElsewhere(id, "from elsewhere")
    }
    await model.syncNow()
    await model.settled()
    #expect(editor.words == nil, "the words went with the editor")
    switch taken {
    case .byAnotherDevicesLock:
      #expect(copiedTexts(model) == ["A 注音"])
    case .byAnotherDevicesDelete:
      #expect(try await stored(id)?.text == "A 注音")
    case .byTheCloseOfTheOpenCopy:
      #expect(try await sealedText(id) == "A 注音")
      #expect(try await lockedCopyTexts() == ["from elsewhere"])
    }
    withExtendedLifetime(editor) {}
  }

  /// Words begun after the press asked for them, before it held the editor.
  @Test(arguments: [true, false])
  func wordsComposedBetweenALockPressAndItsHoldAreInTheLockedNote(isOpenLockedNote: Bool)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id =
      isOpenLockedNote ? try await openLocked(model, "secret") : try await noted(model, "secret")
    let editor = Composing()
    model.editor = editor

    model.pressLock()
    editor.words = {
      model.editTyped(
        id: id, in: model.editedNote, from: "secret", to: "secret 注音")
    }
    try await waitUntil("the press's end") { model.lockPress == nil }
    await model.settled()
    #expect(try await sealedText(id) == "secret 注音")
    #expect(copiedTexts(model) == [], "the words are in a plain note")
    withExtendedLifetime(editor) {}
  }

  enum RowAtThePress: CaseIterable {
    case holdsWhatTheRefusedEditWasTypedOver
    /// The editor went on showing the refused edit over it.
    case holdsATextOfAnotherDevices
  }

  /// The words are begun once the press has asked for them for its seal, so the landing that takes the editor away asks for
  /// them, and the editor was given a plain note.
  @Test(arguments: RowAtThePress.allCases)
  func wordsAskedForByTheLandingOfALockAreInTheLockedNote(_ row: RowAtThePress) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    try await refuseWrites()
    try await edit("Ab", into: id, of: model)
    try await allowWrites()
    if row == .holdsATextOfAnotherDevices {
      try await exec("UPDATE notes SET text = 'B' WHERE id = '\(id)'")
      await model.syncNow()
      await model.settled()
      try #require(model.selectedNote?.text == "B")
      try #require(model.detail?.text == "Ab")
    }
    let editor = Composing()
    model.editor = editor
    var isPlain: Bool?

    model.pressLock()
    editor.words = { [unowned editor] in
      editor.words = {
        let edited = model.editedNote
        isPlain = if case .plain = edited { true } else { false }
        model.editTyped(id: id, in: edited, from: "Ab", to: "Ab 注音")
      }
    }
    try await waitUntil("the press's end") { model.lockPress == nil }
    await model.settled()
    try #require(isPlain == true, "the words were not asked for by the landing")
    #expect(try await sealedText(id) == "Ab 注音")
    #expect(copiedTexts(model) == [], "the words are in a plain note")
    #expect(
      try await lockedCopyTexts() == (row == .holdsATextOfAnotherDevices ? ["B"] : []))
    #expect(model.detail == .lockedLook(LockedLine()), "the lock did not stand")
    #expect(model.noteStoreFailure == nil)
    withExtendedLifetime(editor) {}
  }

  enum LockFromElsewhere: CaseIterable {
    case ofAKnownForm
    case ofALaterForm
  }

  /// Locks the selected note, which holds "A", and has the landing of the lock ask for the words that make it "A 注音". Their
  /// write waits behind the read of the list after that landing until `listReads` is opened.
  private func lockWithWordsAskedForByItsLanding(_ model: AppModel, _ id: String) async throws
    -> Composing
  {
    let editor = Composing()
    model.editor = editor
    await listReads.close()
    model.pressLock()
    editor.words = { [unowned editor] in
      editor.words = {
        model.editTyped(id: id, in: model.editedNote, from: "A", to: "A 注音")
      }
    }
    try await waitUntil("the read behind the lock") { await listReads.heldCount == 1 }
    try #require(model.actsLeft == 2, "no edit waits behind the lock")
    return editor
  }

  /// Puts a newer build's lock into the store's row of the locked note `id`, as a pull does.
  private func replaceTheRowByALaterLock(of id: String) async throws -> LockedNote {
    let held = try #require(try await stored(id)?.blob)
    let lock = laterLock()
    try #require(
      try await otherStore().rewrapLockedBlobs([BlobChange(id: id, expected: held, blob: lock)])
        .map(\.id) == [id])
    return lock
  }

  /// A sync brings another device's lock as the words wait.
  @Test(arguments: LockFromElsewhere.allCases)
  func wordsAskedForByTheLandingOfALockStandInNoPlainNoteThoughAnotherLockCameMeanwhile(
    _ theirs: LockFromElsewhere
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    let editor = try await lockWithWordsAskedForByItsLanding(model, id)
    let later: LockedNote?
    switch theirs {
    case .ofAKnownForm:
      _ = try await replaceTheRow(of: id, with: "from elsewhere")
      later = nil
    case .ofALaterForm:
      later = try await replaceTheRowByALaterLock(of: id)
    }
    await listReads.open()
    try await waitUntil("the press's end") { model.lockPress == nil }
    await model.settled()
    try await waitUntil("the end of an open, where one began") {
      model.besideTheActsLeft == 0 && model.actsLeft == 0
    }

    #expect(try await storedRows().compactMap(\.text) == [], "the words are in a plain note")
    if let later {
      #expect(try await stored(id)?.blob == later)
      #expect(try await lockedCopyTexts() == ["A 注音"])
      #expect(model.detail == .opening(LockedLine(failure: .unlockNoteUnreadable)))
    } else {
      #expect(try await sealedText(id) == "A 注音")
      #expect(try await lockedCopyTexts() == ["from elsewhere"])
      #expect(model.detail == .lockedLook(LockedLine()), "the lock did not stand")
    }
    #expect(model.lockPress == nil)
    #expect(model.lockSheet == nil)
    #expect(model.noteStoreFailure == nil)
    #expect(model.attentionLine == nil)
    withExtendedLifetime(editor) {}
  }

  enum ChangeBehindALock: CaseIterable {
    /// The words are written ahead of the change's commit.
    case asTheWordsWait
    /// The store refused the words, and the next key reaches the same editor once the change has ended.
    case betweenTheRefusedWordsAndTheNextKey
  }

  /// A change moves this device's lock, and with it the key of what is typed on, and never a newer build's.
  @Test(arguments: ChangeBehindALock.allCases, [nil, LockFromElsewhere.ofALaterForm])
  func whatIsTypedIntoANoteThatThisDeviceLockedIsUnderTheNewPasswordOrNamedAfterAChange(
    _ time: ChangeBehindALock, _ theirs: LockFromElsewhere?
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "A")
    await model.syncNow()
    let shown = model.editedNote
    let editor = try await lockWithWordsAskedForByItsLanding(model, id)
    let typed: String
    switch time {
    case .asTheWordsWait:
      if theirs != nil { _ = try await replaceTheRowByALaterLock(of: id) }
      let attempt = Task { await change(model, current: "pw", new: "pw2") }
      try await waitUntil("the commit's turn asked for") { model.actsLeft == 3 }
      await listReads.open()
      #expect(await attempt.value)
      typed = "A 注音"
    case .betweenTheRefusedWordsAndTheNextKey:
      try await refuseWrites()
      await listReads.open()
      await model.settled()
      try await allowWrites()
      if theirs != nil { _ = try await replaceTheRowByALaterLock(of: id) }
      #expect(await change(model, current: "pw", new: "pw2"))
      typed = "A 注音, and on"
      model.editTyped(id: id, in: shown, from: "A 注音", to: typed)
    }
    await model.settled()
    try await waitUntil("the end of each look and open") {
      model.besideTheActsLeft == 0 && model.actsLeft == 0
    }

    #expect(try await storedRows().compactMap(\.text) == [], "the words are in a plain note")
    let note = try #require(try await stored(id))
    let isLeft = theirs != nil && time == .betweenTheRefusedWordsAndTheNextKey
    let holder =
      theirs == nil
      ? note : try #require(try await storedRows().first { $0.blob?.isConflictCopy == true })
    #expect(
      try NotesCrypto.unlockLockedNote(
        try #require(holder.blob), password: isLeft ? "pw" : "pw2"
      ).text == typed)
    #expect(try await storedRows().count == (theirs == nil ? 1 : 2))
    #expect(
      model.attentionLine
        == (theirs == nil
          ? nil
          : .leftNotes(
            LeftNotes(
              ofAKnownForm: isLeft ? [holder.updatedAt] : [], ofALaterForm: [note.updatedAt]))))
    #expect(
      model.detail
        == (theirs == nil
          ? .lockedLook(LockedLine()) : .opening(LockedLine(failure: .unlockNoteUnreadable))))
    withExtendedLifetime(editor) {}
  }

  /// The edit's write spoils another row, so the read of the list after it is refused; the row is mended before the
  /// sync, whose pull waits until the other device's edit is on the server.
  @Test
  func theEditorFollowsASyncThoughTheReadOfTheListAfterTheLastEditWasRefused() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "A")
    await model.syncNow()
    try await refuseReadsOfTheListOnceWritten(id, spoiling: other)
    try await edit("Ab", into: id, of: model)
    try #require(model.noteStoreFailure == .couldNotRead, "the read of the list was not refused")
    #expect(model.detail?.text == "Ab")
    try await readTheListAgain(spoiled: other)

    await line.holdChangesRead(after: 0)
    let sync = Task { await model.syncNow() }
    try await waitUntil("the pull") { await line.heldChangesCount == 1 }
    let key = try #require(try await keychain.masterKey())
    try await api.saveElsewhere(
      id, blob: NotesCrypto.encryptNote("Ab, phone", id: id, key: key),
      updatedAt: millisecondsSince1970())
    await line.releaseHeldChanges()
    await sync.value
    #expect(try await stored(id)?.text == "Ab, phone")
    #expect(model.detail?.text == "Ab, phone", "the editor shows an older text than the row's")
    try await edit("Ab, phone!", into: id, of: model)
    #expect(copiedTexts(model) == [])
  }

  /// The note is left and opened again once the edit is written, and no read of the list has landed since.
  @Test
  func aNoteLeftAndOpenedAgainBeforeTheListIsReadShowsTheEditAndTypingOnMakesNoCopy() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "A")
    try await refuseReadsOfTheListOnceWritten(id, spoiling: other)
    try await edit("Ab", into: id, of: model)
    try #require(model.notes.first { $0.id == id }?.text == "A", "a read of the list landed")
    model.select(other)
    await model.settled()
    model.select(id)
    #expect(model.detail?.text == "Ab", "the editor shows the text from before the edit")

    try await readTheListAgain(spoiled: other)
    try await edit((model.detail?.text ?? "") + "c", into: id, of: model)
    #expect(Set(try await storedRows().map(\.text)) == ["Abc", "other"])
  }

  @Test(arguments: [true, false])
  func aLockPressAsksForTheWordsStillBeingComposed(isOpenLockedNote: Bool) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id =
      isOpenLockedNote
      ? try await openLocked(model, "secret") : try await noted(model, "secret")
    let editor = Composing {
      model.editTyped(
        id: id, in: model.editedNote, from: "secret", to: "secret 注音")
    }
    model.editor = editor

    model.pressLock()
    try await waitUntil("the press's end") {
      model.lockPress == nil && model.selectedNote?.isLocked == true && !model.isOpen(id)
    }
    #expect(try await sealedText(id) == "secret 注音")
    withExtendedLifetime(editor) {}
  }

  @Test
  func wordsBeingComposedInTheEditorAsLockIsPressedAreInTheNoteAndThePressHoldsTheEditor()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    let editor = try await editorOnScreen(of: model)
    try #require(editor.becomeFirstResponder())
    let release = holdTheActs(of: model)
    editor.setMarkedText("ㄓㄨ", selectedRange: NSRange(location: 2, length: 0))
    try #require(editor.markedTextRange != nil, "the simulator's editor composes nothing")

    model.pressLock()
    #expect(editor.markedTextRange == nil, "the press left the words being composed")
    try await waitUntil("the hold") { !editor.isEditable }
    release()
    await model.settled()
    #expect(!model.isOpen(id))
    #expect(try await sealedText(id) == "secretㄓㄨ")
  }

  /// The delete has read what is selected, and reads the list before it selects the neighbour.
  @Test(arguments: [Idiom.mac, .phone])
  func aNoteChosenWhileADeleteReadsTheListStaysChosenAndTakesWhatIsTyped(idiom: Idiom) async throws
  {
    defer { keychain.delete() }
    _ = try await noted(try await launched(), "chosen meanwhile")
    let model = try await relaunched(idiom: idiom)
    let chosen = try #require(model.notes.first?.id)
    for text in ["the neighbour", "deleted"] {
      await theNextMillisecond()
      _ = try await noted(model, text)
    }
    let deleted = try #require(model.selectedNoteID)
    time.asTheNextWaitIsAskedFor = { model.select(chosen) }

    await delete(try #require(model.selectedNote), of: model)
    try #require(try await stored(deleted) == nil)
    #expect(model.selectedNoteID == chosen, "the delete took the selection made meanwhile")
    try await edit("chosen meanwhile, typed on", into: chosen, of: model)
    #expect(try await stored(chosen)?.text == "chosen meanwhile, typed on")
  }

  @Test
  func aDeleteOfANoteThatTheSearchHidesSelectsNoOther() async throws {
    defer { keychain.delete() }
    _ = try await noted(try await launched(), "apple")
    let model = try await relaunched(idiom: .mac)
    let id = try await noted(model, "banana")
    model.searchQuery = "apple"
    try #require(!model.visibleNotes.contains { $0.id == id })
    await delete(try #require(model.selectedNote), of: model)
    #expect(model.selectedNoteID == nil, "a note that nobody chose is open")
  }

  @Test
  func aSelectionMadeWhileADeleteWritesStands() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let victim = try await noted(model, "deleted")
    let other = try await noted(model, "kept")
    model.select(victim)
    await model.settled()
    let release = try await holdTheWriter()

    let row = try #require(model.notes.first { $0.id == victim })
    var isNext = false
    model.act { isNext = true }
    model.pressDelete(row)
    // The act keeps the main actor until it waits for the store, whose writer is held: seen from here, the delete writes
    try await waitUntil("the delete at its write") { isNext && model.actsLeft == 1 }
    model.select(other)
    release()
    await model.settled()
    #expect(
      model.selectedNoteID == other, "the delete moved a selection made after it was asked for")
    #expect(try await stored(victim) == nil)
  }

  @Test
  func anEditTypedIntoAnOpenLockedNoteIsShownBeforeItIsStored() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))
    let release = try await holdTheWriter()

    try type("typed", into: id, of: model)
    #expect(
      model.detail?.text == "typed", "the editor showed the copy's text over the one typed into it")
    release()
    await model.settled()
    #expect(model.detail?.text == "typed")
    #expect(model.isOpen(id))
  }

  @Test
  func typingAfterARefusedEditIsShownOverTheRefusedText() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "typed")
    try await refuseWrites()
    try await edit("refused", into: id, of: model)
    #expect(model.detail?.text == "refused")
    let release = try await holdTheWriter()

    try type("refused, typed on", into: id, of: model)
    #expect(
      model.detail?.text == "refused, typed on",
      "the editor showed the refused edit's text over the new typing")
    release()
    await model.settled()
    #expect(model.detail?.text == "refused, typed on")
    #expect(model.noteStoreFailure == Message.couldNotEdit)
    try await allowWrites()
  }

  @Test
  func twoEditsMadeOneAfterTheOtherLandInTheOrderTheyWereMade() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "")
    try type("typed", into: id, of: model)
    try type("typed more", into: id, of: model)
    await model.settled()
    #expect(
      try await stored(id)?.text == "typed more",
      "the store kept the earlier text over the later one")
    #expect(model.detail?.text == "typed more")
  }

  @Test
  func aTypedUnlockOfARowThatMovedDuringItsDerivationOpensTheNewRow() async throws {
    defer { keychain.delete() }
    let id = try await noted(try await launched(), "secret")
    let before = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in before }.isSealed)
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    try #require(model.detail?.lockedLine?.isWorking == false, "the detail is no prompt")
    let moved = try NotesCrypto.sealLockedNote(
      "moved meanwhile", key: NotesCrypto.makeLockedNoteKey(password: "pw"))

    await derivations.close()
    let open = Task { await model.openLockedNote(id: id, password: "pw") }
    try await waitUntil("the open's derivation") { await derivations.heldCount == 1 }
    _ = try await otherStore().rewrapLockedBlobs([
      BlobChange(id: id, expected: before, blob: moved)
    ])
    try #require(try await stored(id)?.blob == moved)

    await derivations.open()
    await open.value
    #expect(model.isOpen(id))
    #expect(
      model.detail?.lockedLine == nil,
      "the detail stands with \(model.detail?.lockedLine?.failure?.text ?? "no sentence")")
    _ = try #require(model.selectedNote)
    #expect(model.detail?.text == "moved meanwhile")
  }

  /// The note is moved by an act that waits as the open's derivation ends, as a password change's commit does.
  @Test
  func anOpenShowsNothingBeforeTheActsAskedForAndThenWhatTheRowHoldsBehindThem() async throws {
    defer { keychain.delete() }
    let id = try await noted(try await launched(), "secret")
    let key = try NotesCrypto.makeLockedNoteKey(password: "pw")
    let before = try NotesCrypto.sealLockedNote("sealed elsewhere", key: key)
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in before }.isSealed)
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    let release = holdTheActs(of: model)

    let open = Task { await model.openLockedNote(id: id, password: "pw") }
    try await waitUntil("the open's turn asked for") { model.actsLeft == 2 || model.isOpen(id) }
    #expect(!model.isOpen(id), "the open is shown before an act that can move its note")
    _ = try await replaceTheRow(of: id, with: "moved meanwhile")
    release()
    await open.value
    #expect(model.detail == .copy(text: "moved meanwhile"))
    try await edit("typed on", into: id, of: model)
    #expect(try await storedRows().count == 1, "what is typed met another blob than the one shown")
  }

  /// The settle of a change moves the note between its open under the typed password and the turn of the open's own move.
  @Test
  func aNoteThatASettleMovesAsItsTypedOpenWouldMoveItOpensUnderTheSessionsPassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    model.select(left.id)
    await model.settled()
    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
    let moved = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    let release = holdTheActs(of: model)
    let open = Task { await model.openLockedNote(id: left.id, password: "another password 12") }
    try await waitUntil("the move's turn asked for") { model.actsLeft == 2 }
    _ = try await otherStore().rewrapLockedBlobs([
      BlobChange(
        id: left.id, expected: try #require(try await stored(left.id)?.blob), blob: moved)
    ])

    release()
    await open.value
    #expect(
      model.detail == .copy(text: "sealed elsewhere"),
      "the detail stands with \(model.detail?.lockedLine?.failure?.text ?? "no sentence")")
    #expect(try await stored(left.id)?.blob == moved)
  }

  /// The record takes another password as the move of an opened note to the session's one waits for its turn.
  @Test
  func aNoteMovedAsItOpensIsNeverMovedToAPasswordTheSessionNoLongerHolds() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    let reads = await line.keyringReads
    model.select(left.id)
    await model.settled()
    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
    try await waitUntil("the read of the record for the refused open") {
      await line.keyringReads > reads
    }
    try await exec(
      "CREATE TABLE moves (blob BLOB)",
      "CREATE TRIGGER note_move AFTER UPDATE OF blob ON notes BEGIN INSERT INTO moves VALUES (NEW.blob); END"
    )
    await line.holdNextKeyringRead()
    let open = Task { await model.openLockedNote(id: left.id, password: "another password 12") }
    try await waitUntil("the open's read of the record") { await line.heldReadCount == 1 }
    await model.settled()
    let release = holdTheActs(of: model)
    await line.releaseHeldRead()
    try await waitUntil("the move's turn asked for") { model.actsLeft == 2 }
    let attempt = Task { await change(model, current: "pw2", new: "pw3") }
    try await waitUntil("the commit's turn asked for") { model.actsLeft == 3 }

    release()
    await open.value
    #expect(await attempt.value)
    let moves: [Data] = try await withFile { db in
      try await db.read { tx in try tx.values("SELECT blob FROM moves") }
    }
    let onTheOldPassword = moves.filter {
      let blob = LockedNote(bytes: $0)
      return (try? NotesCrypto.unlockLockedNote(blob, password: "pw2").text) == "sealed elsewhere"
    }
    #expect(
      onTheOldPassword == [], "the note was moved to a password that is no longer the account's")
    let blob = try #require(try await stored(left.id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw3").text == "sealed elsewhere")
    #expect(model.isOpen(left.id))
    #expect(model.attentionLine == nil)
  }

  @Test
  func aRowThatCannotBeReadAgainAfterTheDerivationIsSaidNotUnlocked() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    let sealed = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealed }.isSealed)
    model.select(nil)
    await model.settled()
    await model.syncNow()

    await derivations.close()
    model.select(id)
    try await waitUntil("the open's derivation") { await derivations.heldCount == 1 }
    try await exec("DROP TABLE notes")
    await derivations.open()

    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
    #expect(
      model.detail?.lockedLine?.failure == Message.couldNotUnlock,
      "the open ended as though the row were gone")
    #expect(!model.isOpen(id))
  }

  @Test
  func aRowThatCannotBeReadWhenTheOpenBeginsIsSaidAndTheUnlockTriesAgain() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    let sealed = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealed }.isSealed)
    model.select(nil)
    await model.settled()
    await model.syncNow()
    try await exec("ALTER TABLE notes RENAME TO aside")

    model.select(id)
    await model.settled()
    let said = Detail.opening(LockedLine(failure: .couldNotUnlock))
    #expect(model.detail == said, "a failed read of the row left the detail blank")
    #expect(!model.isOpen(id))
    #expect(model.hasVerifiedPassword, "a failed read of the row refused a password")

    try await exec("ALTER TABLE aside RENAME TO notes")
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))
    #expect(model.detail?.lockedLine == nil)
    _ = try #require(model.selectedNote)
    #expect(model.detail?.text == "sealed elsewhere")
  }

  @Test
  func aDiscardedEmptyNoteDoesNotEndARefusedDeletesSentence() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "one")
    await model.openNewNote()
    try await refuseWrites()
    await delete(try #require(model.notes.first { $0.id == id }), of: model)
    #expect(model.attentionLine == .storeFailure(Message.couldNotDelete))

    try await allowWrites()
    model.select(nil)
    await model.settled()
    #expect(model.notes.map(\.id) == [id], "the empty note was not discarded")
    #expect(
      model.attentionLine == .storeFailure(Message.couldNotDelete),
      "a discarded note ended the refused delete's sentence")
  }

  @Test
  func anUndoneLockedRowIsSelectedAgainWithItsLockedDetailStanding() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await delete(try #require(model.selectedNote), of: model)
    #expect(model.selectedNoteID == nil)

    model.undoDelete()
    await model.settled()
    #expect(model.selectedNoteID == id)
    #expect(model.notes.map(\.id) == [id])
    #expect(
      model.detail == .lockedLook(LockedLine()), "the restored row's locked state does not stand")
  }

  /// What takes the text out of the files waits for a read under way, and the note is shown locked before that.
  @Test
  func aLockIsShownWhileAReadHoldsTheStoresLogAndThenTheNotesTextLeavesItsFiles() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let words = "words nobody is to read"
    let id = try await noted(model, words)
    await model.syncNow()
    let release = try await holdTheClears()

    try await locked(model, id: id)
    #expect(model.detail == .lockedLook(LockedLine()))
    try #require(try storeFiles(at: storePath, holding: words) != [], "the read held nothing")

    try await release()
    try await waitUntil("the text to leave the store's files") {
      try storeFiles(at: storePath, holding: words) == []
    }
  }

  @Test
  func aJustSealedNoteLeftAndSelectedAgainStaysOnTheJustSealedLook() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)

    model.select(nil)
    await model.settled()
    model.select(id)
    await model.settled()
    #expect(
      model.detail == .lockedLook(LockedLine()), "the note this session sealed opened by itself")
  }

  @Test
  func aNoteSealedHereThatTheSyncBringsBackLockedByAnotherDeviceOpensByItself() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.syncNow()

    let masterKey = try #require(try await keychain.masterKey())
    try await api.saveElsewhere(
      id, blob: NotesCrypto.encryptNote("secret", id: id, key: masterKey),
      updatedAt: millisecondsSince1970() + 60_000)
    await model.syncNow()
    try #require(try await stored(id)?.isLocked == false, "the pull did not unlock the row")
    try await api.saveElsewhere(
      id,
      lock: NotesCrypto.sealLockedNote(
        "secret", key: NotesCrypto.makeLockedNoteKey(password: "pw")),
      updatedAt: millisecondsSince1970() + 120_000)
    await derivations.close()
    try await waitUntilEnded("the sync") { await model.syncNow() }

    #expect(
      model.detail == .opening(LockedLine(isWorking: true)),
      "a note another device locked again still shows the look of this session's seal")
    await derivations.open()
    try await waitUntil("the open") { model.isOpen(id) }
    #expect(model.detail?.lockedLine == nil)
    _ = try #require(model.selectedNote)
    #expect(model.detail?.text == "secret")
  }

  /// What this device writes over another device's lock of a note that it had sealed before.
  enum WrittenOverTheirLock: CaseIterable {
    case aPasswordChange
    case anEdit
    /// Typed over this session's own blob, before the screen has shown that another one is in the row.
    case anEditTypedBeforeItWasShown
  }

  @Test(arguments: WrittenOverTheirLock.allCases)
  func aNoteSealedHereThatAnotherDeviceReplacedOpensByItselfWhateverThisDeviceWritesToItSince(
    written: WrittenOverTheirLock
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "another note")
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    if written == .anEditTypedBeforeItWasShown { await model.openLockedNote(id: id) }
    let theirs = try await replaceTheRow(of: id, with: "secret, phone")
    switch written {
    case .aPasswordChange:
      model.select(other)
      await model.syncNow()
      await model.settled()
      try #require(model.notes.first { $0.id == id }?.blob == theirs)
      try #require(await change(model, current: "pw", new: "pw2"))
    case .anEdit:
      await model.syncNow()
      try await waitUntil("the open of what the other device locked") {
        model.detail?.text == "secret, phone"
      }
      try await edit("secret, phone, typed on", into: id, of: model)
      model.pressLock()
    case .anEditTypedBeforeItWasShown:
      try await edit("secret, typed on", into: id, of: model)
      model.pressLock()
    }
    await model.settled()
    model.select(nil)
    await model.settled()
    try #require(!model.isOpen(id))

    model.select(id)
    await model.settled()
    try #require(
      model.detail != .lockedLook(LockedLine()),
      "the other device's lock counts as this session's own again")
    try await waitUntil("the open") { model.isOpen(id) }
  }

  @Test
  func aNoteSealedHereOpenedEditedAndLockedAgainStaysOnTheJustSealedLookOnceLeft() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))
    try await edit("edited", into: id, of: model)
    model.pressLock()
    await model.settled()
    #expect(model.detail == .lockedLook(LockedLine()))

    model.select(nil)
    await model.settled()
    model.select(id)
    await model.settled()
    #expect(model.detail == .lockedLook(LockedLine()), "the edit ended the seal here")
  }

  @Test
  func aRelockedNoteTheSessionDidNotSealStaysLockedUntilAnUnlockPressAndOpensByItselfOnceLeft()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    let sealed = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealed }.isSealed)
    model.select(nil)
    await model.settled()
    await model.syncNow()
    model.select(id)
    await model.settled()
    try await waitUntil("the open") { model.isOpen(id) }

    model.pressLock()
    await model.settled()
    #expect(!model.isOpen(id))
    #expect(model.detail == .lockedLook(LockedLine()), "the relock left the note on another look")
    await model.syncNow()
    #expect(!model.isOpen(id), "a sync opened a note the user locked again")
    #expect(model.detail == .lockedLook(LockedLine()))
    #expect(await change(model, current: "pw", new: "pw2"))
    #expect(
      model.detail == .lockedLook(LockedLine()),
      "a finished password change opens a note the user locked again")

    await model.openLockedNote(id: id)
    #expect(model.isOpen(id), "the Unlock press did not open the note locked again")
    #expect(model.detail?.lockedLine == nil)
    _ = try #require(model.selectedNote)
    #expect(model.detail?.text == "sealed elsewhere")

    model.pressLock()
    await model.settled()
    #expect(
      model.detail == .lockedLook(LockedLine()), "the second relock left the note on another look")
    model.select(nil)
    await model.settled()
    await derivations.close()
    model.select(id)
    try await waitUntil("the end of the selection") { model.actsLeft == 0 }
    #expect(
      model.detail == .opening(LockedLine(isWorking: true)), "a relock sealed the note here")
    await derivations.open()
  }

  @Test
  func aWrongPasswordTypedInTheLockSheetKeepsTheSessionsPassword() async throws {
    defer { keychain.delete() }
    let first = try await launched()
    let opened = try await noted(first, "sealed in the first session")
    let plain = try await noted(first, "locked through the sheet")
    first.select(opened)
    await first.settled()
    try await locked(first, id: opened)
    let model = try await relaunched()
    model.select(plain)
    await model.settled()
    model.pressLock()
    #expect(model.lockSheet == LockSheet(noteID: plain))

    // Through the screens a password reaches the session under a standing sheet.
    model.select(opened)
    await model.settled()
    await model.openLockedNote(id: opened, password: "pw")
    #expect(model.isOpen(opened))
    model.select(plain)
    await model.settled()
    #expect(model.lockSheet == LockSheet(noteID: plain))

    await model.submitLockSheet(noteID: plain, password: "typo")
    #expect(model.lockSheet == LockSheet(noteID: plain, isWorking: false, failure: .wrongPassword))
    #expect(model.hasVerifiedPassword, "a typo in the lock sheet dropped the session's password")
    #expect(try await stored(plain)?.isLocked == false)
  }

  @Test
  func anEarlierSpellsSentenceDoesNotStandAgainWhenTheNoteBecomesLockedWhileSelected() async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    model.select(left.id)
    await model.settled()
    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
    await model.openLockedNote(id: left.id, password: "another password 12")
    #expect(model.isOpen(left.id))
    let sealedBefore = try #require(try await stored(left.id)?.blob)
    let moved = try NotesCrypto.sealLockedNote(
      "moved elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    _ = try await otherStore().rewrapLockedBlobs([
      BlobChange(id: left.id, expected: sealedBefore, blob: moved)
    ])

    await derivations.close()
    try await waitUntilEnded("the sync") { await model.syncNow() }
    try await waitUntil("the end of the act that a sync leaves behind it") { model.actsLeft == 0 }
    #expect(
      model.detail == .opening(LockedLine(isWorking: true)),
      "the earlier spell's sentence stands over the locked state")
    await derivations.open()
    try await waitUntil("the open") { model.isOpen(left.id) }
    #expect(model.detail?.lockedLine == nil, "the locked state stands over the note it opened")
    _ = try #require(model.selectedNote)
    #expect(model.detail?.text == "moved elsewhere")
  }

  @Test
  func aSheetWhoseSealRunsIgnoresADismissal() async throws {
    defer { keychain.delete() }
    let id = try await noted(try await launched(), "secret")
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    await line.holdNextKeyringRead()
    model.pressLock()

    let submit = Task { await model.submitLockSheet(noteID: id, password: "pw") }
    try await waitUntil("the seal's read of the record") { await line.heldReadCount > 0 }
    #expect(model.lockSheet?.isWorking == true)
    model.lockSheetDismissed()
    #expect(model.lockSheet?.isWorking == true, "a sheet whose seal runs took a dismissal")

    await line.releaseHeldRead()
    await submit.value
    #expect(model.lockSheet == nil)
    #expect(try await stored(id)?.isLocked == true)
  }

  @Test
  func aSealThatEndsAfterItsSessionEndedLandsNothingInTheNextOne() async throws {
    defer { keychain.delete() }
    let id = try await noted(try await launched(), "secret")
    let model = try await relaunched()
    model.select(id)
    await model.settled()

    func endSession(to password: Password) async throws {
      try await api.replaceKeyring(
        with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: password))
      keychain.delete()
      await model.syncNow()
      try await waitUntil("the unlock screen") { screen(model) == "unlock" }
      await model.unlock(with: password)
      try #require(screen(model) == "ready")
      model.select(id)
      await model.settled()
    }
    func releaseTheHeldRead() async throws {
      try await everythingWritten(by: model) { await line.releaseHeldRead() }
    }

    await line.holdNextKeyringRead()
    model.pressLock()
    let submit = Task { await model.submitLockSheet(noteID: id, password: "pw") }
    try await waitUntil("the sheet's seal at its read") { await line.heldReadCount > 0 }
    try await endSession(to: "another password 12")
    try await releaseTheHeldRead()
    await submit.value
    #expect(
      model.lockSheet == nil, "a sheet's seal of the ended session opened a sheet over the new one")
    #expect(model.lockPress == nil)
    #expect(
      model.hasVerifiedPassword,
      "a sheet's seal of the ended session dropped the new session's password")
    #expect(
      try await stored(id)?.isLocked == false, "a sheet's seal of the ended session sealed the note"
    )

    await line.holdNextKeyringRead()
    model.pressLock()
    try await waitUntil("the first press at its read") { await line.heldReadCount > 1 }
    try await endSession(to: "a third password 12")
    await line.set(.keyringReadsFail)
    try await releaseTheHeldRead()
    #expect(
      model.lockPress == nil, "a press's refusal line of the ended session stands in the new one")
    #expect(model.lockSheet == nil)
    #expect(
      model.hasVerifiedPassword, "a press of the ended session dropped the new session's password")
    await line.set(.none)

    await line.holdNextKeyringRead()
    model.pressLock()
    try await waitUntil("the second press at its read") { await line.heldReadCount > 2 }
    try await endSession(to: "a fourth password 12")
    try await releaseTheHeldRead()
    #expect(
      model.lockSheet == nil, "a refused press of the ended session opened a sheet over the new one"
    )
    #expect(model.lockPress == nil)
    #expect(
      model.hasVerifiedPassword,
      "a refused press of the ended session dropped the new session's password")
    #expect(try await stored(id)?.isLocked == false, "a press of the ended session sealed the note")
  }

  @Test
  func aChangeThatEndsAfterItsSessionEndedLandsNothingInTheNextOne() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    model.openChangeForm()
    await line.holdNextKeyringRead()
    let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change at its read") { await line.heldReadCount > 0 }
    try await api.replaceKeyring(
      with: NotesCrypto.makeKeyring(
        masterKey: NotesCrypto.makeMasterKey(), password: "another password 12"))
    keychain.delete()
    await model.syncNow()
    try await waitUntil("the unlock screen") { screen(model) == "unlock" }
    await model.unlock(with: "another password 12")
    try #require(screen(model) == "ready")

    // Released into a server that holds no keyring: that answer has a sentence, and starts a sync that says it too.
    try await api.removeKeyring()
    await line.releaseHeldRead()
    await attempt.value
    #expect(
      model.changeForm?.failure == nil,
      "a change of the ended session left its sentence in the new one")
    try await waitUntil("the end of a sync at once") { model.besideTheActsLeft == 0 }
    await time.pass(Waits.standard.syncDelay)
    #expect(model.attentionLine == nil, "a change of the ended session began a sync in the new one")
    #expect(model.hasVerifiedPassword)
  }

  @Test
  func aLaunchOnTheMacSelectsTheNewestNoteAndOnThePhoneNothing() async throws {
    defer { keychain.delete() }
    let first = try await launched()
    let older = try await noted(first, "older")
    // Notes made in one millisecond share a place in the list: the list orders by the millisecond of the last edit.
    await theNextMillisecond()
    let newest = try await noted(first, "newest")

    let model = try await relaunched(idiom: .mac)
    #expect(
      model.selectedNoteID == newest, "the launch selected \(model.selectedNoteID ?? "no note")")
    #expect(model.selectedNoteID != older)

    #expect(try await relaunched().selectedNoteID == nil, "the iPhone launch selected a note")
  }

  @Test
  func aDeleteOnTheMacMovesTheSelectionToTheNoteNowAtItsPlace() async throws {
    defer { keychain.delete() }
    _ = try await noted(try await launched(), "first made")
    let model = try await relaunched(idiom: .mac)
    let first = try #require(model.selectedNoteID)
    await theNextMillisecond()
    let second = try await noted(model, "second made")
    await theNextMillisecond()
    let third = try await noted(model, "third made")
    #expect(model.selectedNoteID == third, "a new note on the Mac selects itself")

    model.select(second)
    await model.settled()
    await delete(try #require(model.selectedNote), of: model)
    #expect(model.selectedNoteID == first, "the note after the deleted one now stands at its place")
    await delete(try #require(model.selectedNote), of: model)
    #expect(
      model.selectedNoteID == third, "the deleted note was the last: the new last one is selected")
    await delete(try #require(model.selectedNote), of: model)
    #expect(model.selectedNoteID == nil, "the deleted note was the only one")
  }

  @Test
  func lockIsOfferedForAPlainNoteAndAnOpenCopyAndNeverForASealedOneOrDuringASeal() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    #expect(!model.isLockNoteEnabled, "Lock is offered with no note selected")
    let id = try await noted(model, "secret")
    #expect(model.isLockNoteEnabled, "Lock is not offered for a plain note")

    model.pressLock()
    #expect(!model.isLockNoteEnabled, "Lock is offered while a seal is in flight")
    try await waitUntil("the seal") {
      model.selectedNote?.isLocked == true && model.lockPress == nil
    }
    #expect(!model.isLockNoteEnabled, "Lock is offered for a sealed note with no copy open")

    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))
    #expect(model.isLockNoteEnabled, "Lock is not offered for an open copy")
  }

  @Test
  func anOpenCopysEditsAreSealedIntoItsBlobOneAfterAnother() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))
    #expect(model.detail?.lockedLine == nil, "the locked detail stands over the note it opened")

    try await edit("one", into: id, of: model)
    try await edit("two", into: id, of: model)
    #expect(model.isOpen(id), "an edit of the open copy closed it")
    _ = try #require(model.selectedNote)
    #expect(model.detail?.text == "two")
    let row = try #require(try await stored(id))
    #expect(row.text == nil, "an open copy's edit was stored as text")
    let blob = try #require(row.blob, "the open copy's edit left no blob")
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw").text == "two")
  }

  @Test
  func anEditOfACopyWhoseBlobWasReplacedStaysInItsNoteAndTheOtherTextInALockedCopy() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    _ = try await replaceTheRow(of: id, with: "from elsewhere")

    try await edit("typed over it", into: id, of: model)
    #expect(model.detail == .copy(text: "typed over it"))
    #expect(try await sealedText(id) == "typed over it")
    #expect(try await lockedCopyTexts() == ["from elsewhere"])
    #expect(copiedTexts(model) == [])

    try await edit("typed over it, and on", into: id, of: model)
    #expect(try await sealedText(id) == "typed over it, and on")
    #expect(try await lockedCopyTexts() == ["from elsewhere"], "the next key made another copy")
  }

  @Test
  func aSyncClosesACopyWhoseBlobWasReplacedAndKeepsOneTheStoreStillBacks() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let replaced = try await noted(model, "replaced")
    try await locked(model, id: replaced)
    await model.openLockedNote(id: replaced)
    #expect(model.isOpen(replaced))
    let kept = try await noted(model, "kept")
    try await locked(model, id: kept)
    await model.openLockedNote(id: kept)
    #expect(model.isOpen(kept))
    let sealed = try #require(try await stored(replaced)?.blob)
    let elsewhere = try NotesCrypto.sealLockedNote(
      "from elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    _ = try await otherStore().rewrapLockedBlobs([
      BlobChange(id: replaced, expected: sealed, blob: elsewhere)
    ])

    await model.syncNow()
    await model.settled()
    #expect(!model.isOpen(replaced), "the copy stayed open over a blob it was not opened from")
    #expect(model.isOpen(kept), "the sync closed a copy the store still backs")
  }

  @Test
  func aSyncThatFindsTheOpenNoteSealedOpensItWithTheSessionsPassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    let blob = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in blob }.isSealed)

    await model.syncNow()
    try await waitUntil("the sealed note's open") { model.isOpen(id) }
    _ = try #require(model.selectedNote)
    #expect(model.detail?.text == "sealed elsewhere")
  }

  @Test
  func aSyncLeavesTheJustSealedDetailAsItStands() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    try #require(model.detail == .lockedLook(LockedLine()))

    await model.syncNow()
    #expect(model.detail == .lockedLook(LockedLine()))
    #expect(!model.isOpen(id), "a sync opened the note this session just sealed")
  }

  @Test
  func aFinishedChangeLeavesANoteSealedHereOnTheJustSealedLook() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)

    #expect(await change(model, current: "pw", new: "pw2"))
    #expect(
      model.detail == .lockedLook(LockedLine()), "the change opened the note this session sealed")
    #expect(!model.isOpen(id))
  }

  @Test
  func aTypoAtTheUnlockPromptIsSaidThereAndTheRightPasswordOpensTheNoteAndIsKept() async throws {
    defer { keychain.delete() }
    let first = try await launched()
    let id = try await noted(first, "secret")
    try await locked(first, id: id)
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    try #require(model.detail == .prompt(LockedLine()))

    await model.openLockedNote(id: id, password: "typo")
    #expect(model.detail?.lockedLine?.failure == .wrongPassword)
    #expect(model.detail == .prompt(LockedLine(failure: .wrongPassword)))
    #expect(!model.isOpen(id))
    #expect(!model.hasVerifiedPassword, "a refused password was kept for the session")

    await model.openLockedNote(id: id, password: "pw")
    #expect(model.isOpen(id))
    #expect(model.detail?.lockedLine == nil, "the prompt stands over the note it opened")
    _ = try #require(model.selectedNote)
    #expect(model.detail?.text == "secret")
    #expect(
      model.hasVerifiedPassword, "the password that opened the note was not kept for the session")
  }

  // MARK: A server that does not have this device's notes

  private enum StrangeDatabase: CaseIterable {
    case emptied
    case anotherAccounts

    var server: OtherServer { self == .emptied ? .noKeyring : .anotherKeyring }
  }

  /// Another account's keyring opens under this device's password too: no password tells the two databases apart.
  private func open(_ database: StrangeDatabase, password: Password = "pw") async throws {
    try await api.empty()
    if database == .anotherAccounts {
      try await api.replaceKeyring(
        with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: password))
    }
  }

  private func texts(of model: AppModel) -> [String] {
    model.notes.map { $0.text ?? "locked" }.sorted()
  }

  @Test(arguments: StrangeDatabase.allCases)
  private func aServerWithoutTheNotesKeepsTheKeyAndTheOpenNoteAndItsWindowHasTheTextOfItsCase(
    database: StrangeDatabase
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    await model.syncNow()
    let key = await keychain.read()
    try await open(database)
    try await edit("secret, typed on", into: id, of: model)

    await model.syncNow()
    await model.settled()
    #expect(screen(model) == "ready")
    #expect(await keychain.read() == key)
    #expect(model.isOpen(id), "the open note was closed")
    #expect(model.attentionLine == .serverWithoutTheNotes)
    #expect(await api.row(id) == nil, "a sync that ends at the keyring sent a note")

    model.askToUseThisServer()
    #expect(model.serverSwitch == .asking(database.server))
    model.cancelServerSwitch()
    #expect(model.serverSwitch == nil)
    model.askToUseThisServer()
    model.continueToUseThisServer(database.server)
    let form: ServerSwitch =
      database == .emptied ? .newPassword(FormState()) : .serversPassword(FormState())
    #expect(model.serverSwitch == form)
    model.cancelServerSwitch()
    #expect(model.serverSwitch == nil)
    #expect(await keychain.read() == key)
    #expect(try await sealedText(id) == "secret, typed on")
  }

  @Test(arguments: StrangeDatabase.allCases)
  private func aLockAndAPasswordChangeOnAServerWithoutTheNotesSayItsSentenceAndChangeNothing(
    database: StrangeDatabase
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let locked = try await noted(model, "locked before")
    try await self.locked(model, id: locked)
    let before = try #require(try await stored(locked)?.blob)
    let id = try await noted(model, "secret")
    try await open(database)
    let keyring = try await api.keyring().keyring

    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(model.lockPress == LockPress(noteID: id, failure: .serverWithoutTheNotes))
    try await waitUntil("the sync the press began") {
      model.attentionLine == .serverWithoutTheNotes
    }
    #expect(await change(model, current: "pw", new: "pw2") == false)
    #expect(model.changeForm?.failure == .serverWithoutTheNotes)
    #expect(try await stored(id)?.text == "secret")
    #expect(try await stored(locked)?.blob == before)
    #expect(try await api.keyring().keyring == keyring, "the server's keyring was written")
    #expect(
      model.hasVerifiedPassword, "the password was dropped as one that another device changed")

    let next = try await relaunched()
    next.select(id)
    await next.settled()
    next.pressLock()
    await next.submitLockSheet(noteID: id, password: "pw")
    #expect(next.lockSheet?.failure == .serverWithoutTheNotes)
    #expect(try await stored(id)?.text == "secret")
  }

  @Test
  func anAppThatIsQuitBetweenContinueAndTheEndOfTheFormComesUpWithTheOldKeyAndTheNotes()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")
    await model.syncNow()
    let key = await keychain.read()
    try await open(.anotherAccounts, password: "theirs")
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(.anotherKeyring)
    await model.useThisServer(password: "a typo")
    #expect(model.serverSwitch == .serversPassword(FormState(failure: .wrongPassword)))

    let next = try await relaunched()
    #expect(await keychain.read() == key)
    #expect(texts(of: next) == ["kept"])
    #expect(next.serverSwitch == nil)
    #expect(next.attentionLine == .serverWithoutTheNotes)
    #expect(await api.row(id) == nil)

    // The new password is on its way
    try await open(.emptied)
    await next.syncNow()
    next.askToUseThisServer()
    next.continueToUseThisServer(.noKeyring)
    await line.holdNextKeyringPut()
    let form = Task { await next.useThisServer(password: "new") }
    try await waitUntil("the form at its PUT") { await line.heldPutCount > 0 }
    let last = try await relaunched()
    #expect(await keychain.read() == key)
    #expect(texts(of: last) == ["kept"])
    #expect(last.attentionLine == .serverWithoutTheNotes)
    await line.releaseHeldPut()
    await form.value
  }

  /// Where the Lock press said it, and where the change's form did.
  @Test(arguments: [false, true])
  func theSentenceOfAServerWithoutTheNotesEndsWithTheSyncThatFindsThemOrTheUseOfTheServer(
    isUsed: Bool
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "secret")
    await model.syncNow()
    let copy = await api.copy()
    try await open(.emptied)
    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    try await waitUntil("the sync the press began") {
      model.attentionLine == .serverWithoutTheNotes
    }
    await change(model, current: "pw", new: "pw2")
    #expect(model.lockPress?.failure == .serverWithoutTheNotes)
    #expect(model.changeForm?.failure == .serverWithoutTheNotes)

    if isUsed {
      model.askToUseThisServer()
      model.continueToUseThisServer(.noKeyring)
      #expect(!model.isLockNoteEnabled, "a lock sheet can open over the form")
      await model.useThisServer(password: "new")
    } else {
      try await api.restore(copy)
      await model.syncNow()
    }
    #expect(model.attentionLine == nil)
    #expect(model.lockPress == nil)
    #expect(model.changeForm?.failure == nil)
    #expect(model.isLockNoteEnabled)
  }

  /// A keyring's number says nothing of its database: the emptied server's new keyring has the number the change read.
  @Test
  func aPasswordChangeWhoseServerOpensAnotherDatabaseMeanwhileWritesNoKeyring() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.syncNow()
    let blob = try await stored(id)?.blob
    // The second read of the change is the one before its PUT
    await line.beforeKeyringRead(after: 1) { [api] in
      try await api.empty()
      _ = try await api.putKeyring(
        baseVersion: 0,
        blob: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: "theirs"),
        epoch: api.keyring().epoch)
    }

    await change(model, current: "pw", new: "pw2")
    guard case .present(let standing) = try await api.keyring().keyring else {
      throw DidNot("the server's keyring is gone")
    }
    #expect(standing.version == 1)
    #expect(
      (try? NotesCrypto.unwrapKeyring(standing.blob, password: "theirs")) != nil,
      "the change wrote its keyring over the other database's")
    #expect(model.changeForm?.failure == .serverWithoutTheNotes)
    #expect(try await stored(id)?.blob == blob)
  }

  /// The put is on its way as the server opens the other database, whose keyring has the number that the change read.
  @Test(arguments: StrangeDatabase.allCases)
  private func aKeyringOfADatabaseOpenedAfterTheLastReadOfAPasswordChangeStandsAsItWas(
    database: StrangeDatabase
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.syncNow()
    let blob = try await stored(id)?.blob
    let own = await api.copy()
    try await open(database, password: "theirs")
    let theirs = await api.copy()
    try await api.restore(own)
    await line.beforeNextKeyringPut { [api] in try await api.restore(theirs) }

    #expect(await change(model, current: "pw", new: "pw2") == false)
    #expect(await api.copy() == theirs, "the change wrote into the other database")
    #expect(model.changeForm?.failure == .serverWithoutTheNotes)
    #expect(try await stored(id)?.blob == blob)
    try await waitUntil("the sync the change's end began") {
      model.attentionLine == .serverWithoutTheNotes
    }

    try await api.restore(own)
    await model.syncNow()
    #expect(model.attentionLine == nil)
    #expect(await change(model, current: "pw", new: "pw2"))
    let moved = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(moved, password: "pw2").text == "secret")
  }

  /// What puts a record: the setup, the password change, and the form of a move to another server.
  private enum RecordPut: CaseIterable {
    case setup, change, move

    var failure: Message { self == .change ? .couldNotChangePassword : .couldNotSetUp }
  }

  /// The model where the next press puts a record: `press` is that press, for the password "new", and `failure` the
  /// sentence its form shows then.
  private func atThePut(of put: RecordPut) async throws -> (
    model: AppModel, press: () async -> Void, failure: () -> Message?
  ) {
    if put == .setup {
      let model = try await openModel(keychain: keychain)
      await model.start()
      try #require(screen(model) == "setup")
      return (model, { await model.beginSetup(password: "new") }, { formFailure(model) })
    }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.syncNow()
    if put == .change {
      return (
        model, { await change(model, current: "pw", new: "new") }, { model.changeForm?.failure }
      )
    }
    try await open(.emptied)
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(.noKeyring)
    return (
      model, { await model.useThisServer(password: "new") }, { model.serverSwitch?.form?.failure }
    )
  }

  @Test(arguments: RecordPut.allCases)
  private func aRestartOfTheServerBeforeThePutOfARecordIsNotSeen(put: RecordPut) async throws {
    defer { keychain.delete() }
    let (model, press, failure) = try await atThePut(of: put)
    let puts = await line.keyringPuts
    await line.beforeNextKeyringPut { [api] in try await api.startAgain() }

    await press()
    #expect(failure() == nil)
    #expect(await line.keyringPuts == puts + 2)
    guard case .present(let standing) = try await api.keyring().keyring else {
      throw DidNot("the server has no keyring")
    }
    #expect(standing.version == (put == .change ? 2 : 1))
    let key = try NotesCrypto.unwrapKeyring(standing.blob, password: "new")
    #expect(await keychain.read() == .key(key))
    #expect(screen(model) == "ready")
    #expect(model.serverSwitch == nil)
    #expect(model.changeForm?.isShown != true)
    #expect(model.attentionLine == nil)
    await model.syncNow()
    #expect(model.attentionLine == nil)
    #expect(try await storedRows().allSatisfy { !$0.isWaiting })
  }

  /// The refusal is told of the second transmission alone, by a 409, or by a 412 where the server was started between.
  @Test(arguments: RecordPut.allCases, [false, true])
  private func aPutOfARecordThatWasTakenBeforeItsSecondTransmissionWasRefusedHasSucceeded(
    put: RecordPut, isStartedBetween: Bool
  ) async throws {
    defer { keychain.delete() }
    let (model, press, failure) = try await atThePut(of: put)
    let puts = await line.keyringPuts
    await line.set(.keyringPutIsHeardTwice(startsBetween: isStartedBetween))

    await press()
    #expect(failure() == nil)
    #expect(await line.keyringPuts == puts + 1)
    guard case .present(let standing) = try await api.keyring().keyring else {
      throw DidNot("the server has no keyring")
    }
    #expect(standing.version == (put == .change ? 2 : 1))
    let key = try NotesCrypto.unwrapKeyring(standing.blob, password: "new")
    #expect(await keychain.read() == .key(key))
    #expect(screen(model) == "ready")
    #expect(model.serverSwitch == nil)
    #expect(model.changeForm?.isShown != true)
    #expect(model.hasVerifiedPassword)
    guard put == .change else { return }
    for blob in try await storedRows().compactMap(\.blob) {
      #expect(try NotesCrypto.unlockLockedNote(blob, password: "new").text == "secret")
    }
  }

  /// The server is started again before the put, and another device changes the password on it before the next read.
  @Test func aChangeThatAStartAndAnotherDevicesChangeCameBeforeCommitsNothing() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let sealed = try #require(try await stored(id)?.blob)
    let masterKey = try #require(try await keychain.masterKey())
    let theirs = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12")
    let puts = await line.keyringPuts
    await line.beforeNextKeyringPut { [api] in
      try await api.startAgain()
      try await api.replaceKeyring(with: theirs)
    }

    #expect(await change(model, current: "pw", new: "pw2") == false)
    #expect(model.changeForm?.failure == .changedElsewhere)
    #expect(!model.hasVerifiedPassword)
    #expect(await line.keyringPuts == puts + 1)
    #expect(
      try await api.keyring().keyring == .present(KeyringResponse(version: 2, blob: theirs)))
    #expect(try await stored(id)?.blob == sealed)
    #expect(!model.hasPendingCommit)
  }

  /// Another device changed the password first, and the read that would say so finds no server: the refusal may be of this
  /// device's own change as well, so nothing is said of another device.
  @Test func aRefusedChangeWhoseLookAtTheRecordFindsNoServerSaysToConnectAndCommitsNothing()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let sealed = try #require(try await stored(id)?.blob)
    let masterKey = try #require(try await keychain.masterKey())
    let theirs = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12")
    await line.beforeNextKeyringPut { [api, line] in
      try await api.replaceKeyring(with: theirs)
      await line.set(.keyringReadsFail)
    }

    #expect(await change(model, current: "pw", new: "pw2") == false)
    #expect(model.changeForm?.failure == .noConnection)
    #expect(try await stored(id)?.blob == sealed)
    await line.set(.none)
    #expect(await change(model, current: "pw", new: "pw2") == false)
    #expect(model.changeForm?.failure == .wrongPassword)
  }

  @Test(arguments: RecordPut.allCases)
  private func aServerThatStartsAgainBeforeEachPutOfARecordIsToldOfAsOneThatFailed(
    put: RecordPut
  ) async throws {
    defer { keychain.delete() }
    let (_, press, failure) = try await atThePut(of: put)
    let before = await api.copy()
    let puts = await line.keyringPuts
    await line.set(.startsBeforeEachKeyringPut)

    await press()
    #expect(failure() == put.failure)
    #expect(await line.keyringPuts == puts + 2)
    #expect(await api.copy() == before)

    await line.set(.none)
    await press()
    #expect(failure() == nil)
  }

  /// The server is started again before the put, and has gone as the record is read once more.
  @Test(arguments: RecordPut.allCases)
  private func aServerThatIsGoneAfterItsRestartBeforeThePutOfARecordIsToldOfAsNoConnection(
    put: RecordPut
  ) async throws {
    defer { keychain.delete() }
    let (_, press, failure) = try await atThePut(of: put)
    let before = await api.copy()
    await line.beforeNextKeyringPut { [api, line] in
      try await api.startAgain()
      await line.set(.keyringReadsFail)
    }

    await press()
    #expect(failure() == .noConnection)
    #expect(await api.copy() == before)

    await line.set(.none)
    await press()
    #expect(failure() == nil)
  }

  /// The form stood while the server was started, days ago it may be, and the server is started once more as the form is
  /// submitted.
  @Test(arguments: [RecordPut.setup, .move])
  private func aStartWhileTheFormOfANewPasswordStoodCostsItsPressNothing(put: RecordPut)
    async throws
  {
    defer { keychain.delete() }
    let (model, press, failure) = try await atThePut(of: put)
    try await api.startAgain()
    let puts = await line.keyringPuts
    await line.beforeNextKeyringPut { [api] in try await api.startAgain() }

    await press()
    #expect(failure() == nil)
    #expect(screen(model) == "ready")
    #expect(
      await line.keyringPuts == puts + 2, "the first put was on a start from before the press")
  }

  /// Another device makes its password between this form's read of the record and its put.
  @Test(arguments: [RecordPut.setup, .move])
  private func aPasswordMadeElsewhereBetweenAFormsReadAndItsPutIsAskedFor(put: RecordPut)
    async throws
  {
    defer { keychain.delete() }
    let (model, press, failure) = try await atThePut(of: put)
    let puts = await line.keyringPuts
    let theirs = try NotesCrypto.makeKeyring(
      masterKey: NotesCrypto.makeMasterKey(), password: "theirs")
    await line.beforeNextKeyringPut { [api] in try await api.replaceKeyring(with: theirs) }

    await press()
    #expect(await line.keyringPuts == puts + 1)
    guard case .present(let standing) = try await api.keyring().keyring else {
      throw DidNot("the server has no keyring")
    }
    #expect(standing.blob == theirs, "the form wrote over the password that is there")
    switch put {
    case .setup:
      #expect(screen(model) == "unlock")
      #expect(formFailure(model) == .wrongPassword)
    case .move:
      #expect(model.serverSwitch == .serversPassword(FormState(failure: .wrongPassword)))
    case .change:
      throw DidNot("a change makes no first password")
    }
    #expect(failure() == .wrongPassword)
  }

  /// The setup screen can stand for days: a password was made on another device, on a server started since.
  @Test func aSetupOnAServerStartedSinceWithAPasswordByNowAsksForThatOne() async throws {
    defer { keychain.delete() }
    let model = try await openModel(keychain: keychain)
    await model.start()
    try #require(screen(model) == "setup")
    try await open(.anotherAccounts, password: "theirs")
    let theirs = await api.copy()

    await model.beginSetup(password: "mine")
    #expect(screen(model) == "unlock")
    #expect(formFailure(model) == .wrongPassword)
    #expect(await api.copy() == theirs, "the setup wrote over the password that is there")
    await model.unlock(with: "theirs")
    #expect(screen(model) == "ready")
  }

  /// The other database's keyring opens under the very password that the change was to: it says nothing of this one's.
  @Test(arguments: StrangeDatabase.allCases)
  private func aPasswordChangeWhoseAnswerIsLostToAServerWithoutTheNotesSaysItsSentence(
    database: StrangeDatabase
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.syncNow()
    let blob = try await stored(id)?.blob
    // The third read of the change is the one after its PUT
    await line.beforeKeyringRead(after: 2) { [api] in
      try await api.empty()
      if database == .anotherAccounts {
        try await api.replaceKeyring(
          with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: "pw2"))
      }
    }
    await line.set(.keyringPutAnswerIsLost)

    #expect(await change(model, current: "pw", new: "pw2") == false)
    #expect(model.changeForm?.failure == .serverWithoutTheNotes)
    #expect(try await stored(id)?.blob == blob, "the note was moved to a password no record has")
    try await waitUntil("the sync the change's end began") {
      model.attentionLine == .serverWithoutTheNotes
    }
  }

  /// The change read the server that had the notes, and its end sets the session's password.
  @Test
  func theKeyIsReplacedOnceAPasswordChangeThatRunsHasEnded() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.syncNow()
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    try await open(.emptied)
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(.noKeyring)
    let form = Task { await model.useThisServer(password: "new") }
    try await waitUntil("the server's new keyring") {
      if case .present = try await api.keyring().keyring { true } else { false }
    }
    #expect(model.serverSwitch == .newPassword(FormState(isWorking: true)))
    await line.releaseHeldPut()
    await attempt.value
    await form.value

    #expect(model.serverSwitch == nil)
    let blob = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
    _ = try await noted(model, "locked on the new server")
    try await locked(model, id: try #require(model.selectedNoteID))
    let sealed = try #require(model.selectedNote?.blob)
    #expect(
      (try? NotesCrypto.unlockLockedNote(sealed, password: "new")) != nil,
      "the change's end put the other server's password back")
  }

  /// Runs `act` in the main actor's next turn after the one in which the form of a change that runs ends its work.
  private static func asTheChangesFormEnds(
    _ model: AppModel, _ act: @escaping @MainActor @Sendable () async -> Void
  ) {
    withObservationTracking {
      _ = model.changeForm
    } onChange: {
      Task { @MainActor in
        guard model.changeForm?.isWorking == false else {
          return asTheChangesFormEnds(model, act)
        }
        await act()
      }
    }
  }

  /// The second change is pressed in the moment that the first one's form ends, before the first has ended itself.
  @Test
  func theKeyIsReplacedOnceAPasswordChangePressedAsAnotherEndsHasEnded() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    await model.syncNow()
    let (ends, end) = AsyncStream.makeStream(of: Void.self)
    await line.holdNextKeyringPutAnswer()
    let first = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the first change at its PUT") { await line.heldPutCount == 1 }
    Self.asTheChangesFormEnds(model) {
      await model.changePassword(current: "pw2", new: "pw3")
      end.yield()
    }
    await line.holdNextKeyringRead()
    await line.releaseHeldPut()
    await first.value
    try await waitUntil("the second change at its first read") { await line.heldReadCount == 1 }
    try #require(model.changeForm?.isWorking == true)

    try await open(.emptied)
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(.noKeyring)
    let log = SystemLog(of: "session")
    let form = Task { await model.useThisServer(password: "new") }
    try await waitUntil("the server's new keyring") {
      if case .present = try await api.keyring().keyring { true } else { false }
    }
    guard case .present(let keyring) = try await api.keyring().keyring else {
      throw DidNot("the server's new keyring is gone")
    }
    let newKey = try NotesCrypto.keyringKeyID(keyring.blob)
    _ = try await log.lines(with: "the key's wait") {
      $0 == "the server's key \(newKey) waits for the end of a password change"
    }
    #expect(
      model.serverSwitch == .newPassword(FormState(isWorking: true)),
      "the key was replaced under a password change that ran")
    await line.releaseHeldRead()
    for await _ in ends { break }
    await form.value
    #expect(model.serverSwitch == nil)
    #expect(model.changeForm?.failure == nil)
    #expect(try await stored(id)?.text == "secret")
  }

  /// The server has the new password then, and the device its old key.
  @Test
  func aNewPasswordWhoseAnswerWasLostLeavesTheOldKeyAndTheServersPasswordOpensIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")
    await model.syncNow()
    let key = await keychain.read()
    try await open(.emptied)
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(.noKeyring)
    await line.set(.keyringPutAnswerIsLost)
    await model.useThisServer(password: "new")
    #expect(model.serverSwitch == .newPassword(FormState(failure: .noConnection)))
    #expect(await keychain.read() == key)
    await line.set(.none)

    let next = try await relaunched()
    #expect(next.attentionLine == .serverWithoutTheNotes)
    next.askToUseThisServer()
    #expect(next.serverSwitch == .asking(.anotherKeyring))
    next.continueToUseThisServer(.anotherKeyring)
    await next.useThisServer(password: "new")
    #expect(next.serverSwitch == nil)
    #expect(next.attentionLine == nil)
    #expect(await keychain.read() != key)
    #expect(await api.row(id) != nil, "the note did not go up")
  }

  /// A password was made on another device as the form for a new one stood open.
  @Test
  func theFormForANewPasswordOfAServerThatHasOneByNowAsksForThatOneAndRefusesAWrongOne()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")
    await model.syncNow()
    let key = await keychain.read()
    try await open(.emptied)
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(.noKeyring)
    try await open(.anotherAccounts, password: "theirs")
    let keyring = try await api.keyring().keyring

    await model.useThisServer(password: "mine")
    #expect(model.serverSwitch == .serversPassword(FormState(failure: .wrongPassword)))
    #expect(await keychain.read() == key)
    #expect(await api.row(id) == nil)
    await model.useThisServer(password: "theirs")
    #expect(model.serverSwitch == nil)
    #expect(model.attentionLine == nil)
    #expect(await api.row(id) != nil, "the note did not go up")
    #expect(try await api.keyring().keyring == keyring, "the server's keyring was written")
  }

  @Test
  func theFormForTheServersPasswordOfAServerThatHasNoneByNowAsksForANewOne() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")
    await model.syncNow()
    let key = await keychain.read()
    try await open(.anotherAccounts, password: "theirs")
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(.anotherKeyring)
    try await open(.emptied)

    await model.useThisServer(password: "theirs")
    #expect(model.serverSwitch == .newPassword(FormState()))
    #expect(
      try await api.keyring().keyring == .absent, "a typed password was made the server's unasked")
    #expect(await keychain.read() == key)
    await model.useThisServer(password: "new")
    #expect(model.serverSwitch == nil)
    #expect(model.attentionLine == nil)
    #expect(await api.row(id) != nil, "the note did not go up")
  }

  private func textField(in view: UIView) -> UITextField? {
    view as? UITextField ?? view.subviews.lazy.compactMap { textField(in: $0) }.first
  }

  /// The server has a password, has none as the first one is tried, and has one again as the new one is.
  @Test
  func eachFormOfUseThisServerComesWithAnEmptyField() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    try await open(.anotherAccounts, password: "theirs")
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(.anotherKeyring)
    let window = try await onScreen(UseThisServerSheet(model: model))
    try await waitUntil("the server's password's field") { textField(in: window) != nil }
    let first = try #require(textField(in: window))
    first.insertText("a typo")
    try #require(first.text == "a typo")

    try await open(.emptied)
    await model.useThisServer(password: "a typo")
    try #require(model.serverSwitch == .newPassword(FormState()))
    try await waitUntil("the new password's field") {
      textField(in: window).map { $0 !== first } == true
    }
    let second = try #require(textField(in: window))
    #expect(second.text == "")
    second.insertText("mine")

    try await open(.anotherAccounts, password: "theirs")
    await model.useThisServer(password: "mine")
    try #require(model.serverSwitch == .serversPassword(FormState(failure: .wrongPassword)))
    try await waitUntil("the server's password's field again") {
      textField(in: window).map { $0 !== second } == true
    }
    #expect(
      textField(in: window)?.text == "", "the field holds what was typed into an earlier form")
  }

  /// The new key lives as long as the app does. The next launch has the old one, and the server's password takes it back.
  @Test
  func aNewServersKeyTheKeychainRefusesServesUntilTheNextLaunchWhichAsksForItsPassword()
    async throws
  {
    defer { keychain.delete() }
    _ = try await launched()
    let old = await keychain.read()
    var refusingUpdate = SecItemCalls.system
    refusingUpdate.update = { _, _ in errSecInteractionNotAllowed }
    let refusing = MasterKeychain(service: keychain.service, calls: refusingUpdate)
    let model = try await openModel(keychain: refusing)
    await model.start()
    let id = try await noted(model, "kept")
    try await open(.emptied)
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(.noKeyring)
    await model.useThisServer(password: "new")
    #expect(model.serverSwitch == nil)
    #expect(model.attentionLine == nil)
    #expect(await api.row(id) != nil, "the note did not go up")
    #expect(await refusing.read() != old)
    #expect(await keychain.read() == old)

    let next = try await relaunched()
    #expect(texts(of: next) == ["kept"])
    #expect(next.attentionLine == .serverWithoutTheNotes)
    next.askToUseThisServer()
    #expect(next.serverSwitch == .asking(.anotherKeyring))
    next.continueToUseThisServer(.anotherKeyring)
    await next.useThisServer(password: "new")
    #expect(next.serverSwitch == nil)
    #expect(next.attentionLine == nil)
    #expect(await keychain.read() == refusing.read())
  }

  @Test(arguments: StrangeDatabase.allCases)
  private func twoDevicesSyncOnOnceTheirServerHasItsDatabaseBackAndNoPasswordIsAsked(
    database: StrangeDatabase
  ) async throws {
    defer { keychain.delete() }
    let first = try await launched()
    _ = try await noted(first, "both have it")
    await first.syncNow()
    let second = try await device("second")
    defer { second.keychain.delete() }
    await second.model.start()
    await second.model.unlock(with: "pw")
    try #require(texts(of: second.model) == ["both have it"])
    let key = await keychain.read()
    let theirs = await api.copy()

    try await open(database)
    _ = try await noted(first, "typed on the first")
    _ = try await noted(second.model, "typed on the second")
    for model in [first, second.model] {
      await model.syncNow()
      #expect(model.attentionLine == .serverWithoutTheNotes)
    }
    // The window was open, and its password typed, as the server got its notes back
    first.askToUseThisServer()
    first.continueToUseThisServer(database.server)
    try await api.restore(theirs)
    await first.useThisServer(password: "another")
    #expect(first.serverSwitch == nil)
    for model in [first, second.model, first, second.model] { await model.syncNow() }

    for model in [first, second.model] {
      #expect(screen(model) == "ready")
      #expect(model.attentionLine == nil)
      #expect(texts(of: model) == ["both have it", "typed on the first", "typed on the second"])
    }
    #expect(await keychain.read() == key)
    #expect(await second.keychain.read() == key)
    #expect(try await keyringVersion() == 1, "a password was made on the server")
  }

  @Test(arguments: StrangeDatabase.allCases)
  private func eachDeviceIsMovedToTheNewServerByItsOwnPressAndBothHaveEveryTextAfter(
    database: StrangeDatabase
  ) async throws {
    defer { keychain.delete() }
    let first = try await launched()
    _ = try await noted(first, "both have it")
    let secret = try await openLocked(first, "secret")
    await first.syncNow()
    let second = try await device("second")
    defer { second.keychain.delete() }
    await second.model.start()
    await second.model.unlock(with: "pw")
    try await open(database, password: "new")
    try await edit("secret, typed on", into: secret, of: first)
    _ = try await noted(first, "typed on the first")
    _ = try await noted(second.model, "typed on the second")
    first.select(secret)
    await first.settled()

    await first.syncNow()
    first.askToUseThisServer()
    first.continueToUseThisServer(database.server)
    await first.useThisServer(password: "new")
    #expect(first.attentionLine == nil)
    #expect(first.isOpen(secret), "the open locked note was closed")
    try await edit("secret, typed on, and on", into: secret, of: first)
    await second.model.syncNow()
    #expect(second.model.attentionLine == .serverWithoutTheNotes, "the first's press moved both")
    second.model.askToUseThisServer()
    #expect(second.model.serverSwitch == .asking(.anotherKeyring))
    second.model.continueToUseThisServer(.anotherKeyring)
    await second.model.useThisServer(password: "new")
    for model in [first, second.model, first] { await model.syncNow() }

    for model in [first, second.model] {
      #expect(model.attentionLine == nil)
      #expect(
        texts(of: model) == ["both have it", "locked", "typed on the first", "typed on the second"])
    }
    #expect(await keychain.read() == second.keychain.read())
    let moved = try #require(second.model.notes.first { $0.id == secret }?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(moved, password: "pw").text == "secret, typed on, and on",
      "a locked note went up under another password than the one it was locked with")
  }

  @Test
  func theSentenceOfTheNotesAPasswordChangeLeftEndsWithTheMoveToAnotherServer() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    try await open(.emptied)
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(.noKeyring)
    await model.useThisServer(password: "new")
    #expect(try await stored(left.id)?.isLocked == true)
    #expect(
      model.attentionLine == nil,
      "one locked note is named as on its former password, on a server where every one is")
    await delete(try #require(model.notes.first { $0.id == left.id }), of: model)
    model.undoDelete()
    await model.settled()
    try await waitUntil("the end of a look at the note that is back") {
      model.besideTheActsLeft == 0
    }
    #expect(try await stored(left.id)?.isLocked == true)
    #expect(model.attentionLine == nil, "the note that is back is named as a change's")
  }

  /// The note that a change left is back as the device moves to another server, and the look at it ends once it has moved:
  /// the key's write is held until that look has begun, and the look's derivation until the device has moved.
  @Test
  func aLookAtANoteThatIsBackNamesNoneOnceTheDeviceHasMovedToAnotherServer() async throws {
    defer { keychain.delete() }
    let isHeld = OSAllocatedUnfairLock(initialState: false)
    let isWriting = OSAllocatedUnfairLock(initialState: false)
    let goesOn = DispatchSemaphore(value: 0)
    var held = SecItemCalls.system
    held.update = { query, attributes in
      if isHeld.withLock({ $0 }) {
        isWriting.withLock { $0 = true }
        goesOn.wait()
      }
      return SecItemCalls.system.update(query, attributes)
    }
    let model = try await openModel(
      keychain: MasterKeychain(service: keychain.service, calls: held))
    await model.start()
    await model.beginSetup(password: "pw")
    let left = try await leftByAChange(model)
    try await open(.emptied)
    await model.syncNow()
    await delete(try #require(model.notes.first { $0.id == left.id }), of: model)
    model.askToUseThisServer()
    model.continueToUseThisServer(.noKeyring)
    isHeld.withLock { $0 = true }
    let move = Task { await model.useThisServer(password: "new") }
    try await waitUntil("the write of the new key") { isWriting.withLock { $0 } }

    await derivations.close()
    model.undoDelete()
    model.act {
      #expect(model.besideTheActsLeft == 1)
      goesOn.signal()
    }
    try await waitUntilEnded("the move") { _ = await move.value }
    try await waitUntil("the look's derivation, which outlasts the move") {
      await derivations.heldCount == 1
    }
    await derivations.open()
    try await waitUntil("the end of the look at the note that is back") {
      model.besideTheActsLeft == 0
    }
    #expect(model.serverSwitch == nil)
    #expect(try await stored(left.id)?.isLocked == true)
    #expect(model.attentionLine == nil, "the note that is back is named as a change's")
  }

  @Test
  func aPasswordChangeWhoseCommitIsKeptLandsOnceTheDeviceUsesAnotherServer() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.syncNow()
    try await exec(
      "CREATE TRIGGER refuse_commit BEFORE UPDATE OF blob ON notes "
        + "BEGIN SELECT RAISE(ABORT, 'refused'); END")
    await change(model, current: "pw", new: "pw2")
    try #require(model.hasPendingCommit)
    try await open(.emptied)
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(.noKeyring)
    await model.useThisServer(password: "new")
    try #require(model.hasPendingCommit)

    // Another device of the new server locked a note, under the very password that the change was from
    let theirs = UUID().uuidString.lowercased()
    let key = try #require(try await keychain.masterKey())
    let theirLock = try NotesCrypto.sealLockedNote(
      "theirs", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    _ = try await api.putNote(
      id: theirs, base: .none, sameAsBase: false,
      content: .live(NotesCrypto.encryptLockedNote(theirLock, id: theirs, key: key)),
      epoch: api.keyring().epoch)
    try await exec("DROP TRIGGER refuse_commit")
    await model.syncNow()
    #expect(!model.hasPendingCommit)
    await model.syncNow()
    #expect(try await stored(theirs)?.blob == theirLock)
    #expect(try await stored(id)?.isWaiting == false, "the note the commit moved did not go up")
    #expect(model.attentionLine == nil, "a note is named that no change of this server left")
    model.select(id)
    await model.settled()
    await delete(try #require(model.selectedNote), of: model)
    model.undoDelete()
    await model.settled()
    try await waitUntil("the end of the look at the note that is back") {
      model.besideTheActsLeft == 0
    }
    #expect(model.attentionLine == nil, "a note that kept its password is named as a change's")
    let blob = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
    _ = try await noted(model, "locked on the new server")
    model.pressLock()
    try await waitUntil("the seal") { model.selectedNote?.isLocked == true }
    let sealed = try #require(model.selectedNote?.blob)
    #expect(
      (try? NotesCrypto.unlockLockedNote(sealed, password: "new")) != nil,
      "the kept change's end put the other server's password back")
  }

  @Test
  func aKeyGoneFromTheKeychainTakesTheSessionDownToTheUnlockScreen() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let opened = try await noted(model, "secret")
    try await locked(model, id: opened)
    await model.openLockedNote(id: opened)
    #expect(model.isOpen(opened))
    let deleted = try await noted(model, "deleted")
    _ = try await noted(model, "plain")
    let masterKey = try #require(try await keychain.masterKey())
    try await api.replaceKeyring(
      with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12"))
    model.pressLock()
    try await waitUntil("the lock sheet") { model.lockSheet != nil }
    await delete(try #require(model.notes.first(where: { $0.id == deleted })), of: model)
    try #require(model.undoOffer != nil)
    try #require(model.isOpen(opened))
    keychain.delete()

    await model.syncNow()
    try await waitUntil("the unlock screen") { screen(model) == "unlock" }
    #expect(unlockPrompt(model) == .unlockFirstDevicePrompt)
    #expect(!model.isOpen(opened), "a copy outlived the session")
    #expect(model.lockSheet == nil, "the lock sheet outlived the session")
    #expect(model.undoOffer == nil, "the undo offer outlived the session")
    #expect(model.notes.isEmpty, "the list outlived the session")
    #expect(model.selectedNoteID == nil, "the selection outlived the session")
    #expect(!model.hasVerifiedPassword)
  }

  @Test
  func aKeyGoneFromTheKeychainDropsTheKeptCommit() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    try await refuseWrites()
    await change(model, current: "pw", new: "pw2")
    try #require(model.hasPendingCommit)
    try await allowWrites()
    keychain.delete()

    await model.syncNow()
    try await waitUntil("the unlock screen") { screen(model) == "unlock" }
    #expect(!model.hasPendingCommit, "a commit of the old session is kept for the next one")
  }

  @Test
  func aChangeAnotherDeviceBeatCommitsNothingAndDropsTheSessionsPassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let sealed = try #require(try await stored(id)?.blob)
    let masterKey = try #require(try await keychain.masterKey())
    let theirs = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "another password 12")
    await line.beforeNextKeyringPut { try await api.replaceKeyring(with: theirs) }

    #expect(await change(model, current: "pw", new: "pw2") == false)
    #expect(model.changeForm?.failure == .changedElsewhere)
    #expect(
      !model.hasVerifiedPassword,
      "the password another device replaced is still kept for the session")
    #expect(!model.hasPendingCommit)
    #expect(try await stored(id)?.blob == sealed, "a refused change re-wrapped the note")
  }

  @Test
  func aChangeWhosePutLandedAndWhoseAnswerWasLostIsCommitted() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await line.set(.keyringPutAnswerIsLost)

    #expect(await change(model, current: "pw", new: "pw2"))
    #expect(model.changeForm?.failure == nil)
    #expect(try await keyringVersion() == 2)
    let blob = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
  }

  @Test
  func aChangeWhosePutNeverArrivedSaysToConnectAndLeavesTheOldPasswordEverywhere() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let sealed = try #require(try await stored(id)?.blob)
    await line.set(.keyringPutNeverArrives)

    #expect(await change(model, current: "pw", new: "pw2") == false)
    #expect(model.changeForm?.failure == .noConnection)
    #expect(try await keyringVersion() == 1)
    #expect(
      try await stored(id)?.blob == sealed, "a change the server never took re-wrapped the note")
    #expect(!model.hasPendingCommit)
    #expect(model.hasVerifiedPassword, "a lost connection dropped a password nothing refused")
  }

  @Test
  func aCopyOpenAcrossAChangeGoesOnTakingEditsUnderTheNewPassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))

    #expect(await change(model, current: "pw", new: "pw2"))
    try await edit("edited after the change", into: id, of: model)
    #expect(model.isOpen(id), "the first edit after the change closed the copy")
    let blob = try #require(try await stored(id)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(blob, password: "pw2").text
        == "edited after the change")
  }

  /// The press has the keyring's word for the password before the change; its write waits until the record has the new one.
  @Test(arguments: [true, false])
  func aLockPressAPasswordChangeOvertookSealsNothingAndKeepsTheNewPassword(
    sessionHoldsPassword: Bool
  ) async throws {
    defer { keychain.delete() }
    var model = try await launched()
    let id = try await noted(model, "secret")
    if !sessionHoldsPassword {
      model = try await relaunched()
      model.select(id)
      await model.settled()
    }
    let log = SystemLog(of: "session")
    let release = holdTheActs(of: model)
    model.pressLock()
    let sheet =
      sessionHoldsPassword ? nil : Task { await model.submitLockSheet(noteID: id, password: "pw") }
    try await waitUntil("the seal's turn asked for") { model.actsLeft == 2 }
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the commit's turn asked for") { model.actsLeft == 3 }

    release()
    #expect(await attempt.value)
    await sheet?.value
    await model.settled()
    #expect(try await stored(id)?.text == "secret", "the note was sealed under the old password")
    let why =
      sessionHoldsPassword
      ? "the session no longer holds the password it was pressed with"
      : "the session holds another password than the one typed"
    _ = try await log.lines(with: "why the press ended") {
      $0.contains(id) && $0.contains(why)
    }
    if sessionHoldsPassword {
      #expect(model.lockPress == LockPress(noteID: id, failure: .couldNotLock))
    } else {
      #expect(model.lockSheet == LockSheet(noteID: id, failure: .couldNotLock))
      model.lockSheetDismissed()
    }
    model.pressLock()
    try await waitUntil("the second press's end") { try await stored(id)?.isLocked == true }
    let blob = try #require(try await stored(id)?.blob)
    #expect(
      (try? NotesCrypto.unlockLockedNote(blob, password: "pw2").text) == "secret",
      "the press before put the old password back")
  }

  @Test
  func aNoteLockedByHandStaysLockedAsAChangeRewrapsItThoughNoReadOfTheListLands() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    try await refuseReadsOfTheListOnceWritten(id, spoiling: other)

    #expect(await change(model, current: "pw", new: "pw2"))
    try #require(model.noteStoreFailure == .couldNotRead, "a read of the list landed")
    #expect(model.detail == .lockedLook(LockedLine()), "the note opens by itself")
    try await readTheListAgain(spoiled: other)
    await model.syncNow()
    #expect(model.detail == .lockedLook(LockedLine()))
    let blob = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
  }

  /// The seal's write waits for the store as the record takes the new password.
  @Test
  func aNoteWhoseSealIsBeingWrittenAsTheRecordTakesANewPasswordIsMovedToIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let id = try await noted(model, "secret")
    try await refuseReadsOfTheListOnceWritten(id, spoiling: other)
    let release = try await holdTheWriter()
    model.pressLock()
    try await waitUntil("the seal's turn") { model.actsLeft == 1 }
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the record's new password") { await line.heldPutCount == 1 }

    await line.releaseHeldPut()
    release()
    #expect(await attempt.value)
    try await readTheListAgain(spoiled: other)
    let blob = try #require(try await stored(id)?.blob, "the press sealed nothing")
    #expect(
      (try? NotesCrypto.unlockLockedNote(blob, password: "pw2").text) == "secret",
      "the note stays locked under the old password")
    #expect(model.attentionLine == nil)
    #expect(model.lockPress == nil)
  }

  enum PasswordDropped: CaseIterable {
    /// A note locked elsewhere refuses the session's password, and so does the record by the time it is asked.
    case asStale
    case byAChangeAnotherDeviceBeat
  }

  /// The press has the record's word for the password before another device changes it; its write waits until the session
  /// dropped it.
  @Test(arguments: PasswordDropped.allCases)
  func aLockPressWhosePasswordTheSessionDroppedSealsNothingAndDoesNotPutItBack(
    _ dropped: PasswordDropped
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let elsewhere = try await noted(model, "sealed elsewhere")
    let id = try await noted(model, "secret")
    let sealed = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    let masterKey = try #require(try await keychain.masterKey())
    let changed = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "pw2")
    if dropped == .asStale {
      try #require(
        try await otherStore().sealPlainNote(id: elsewhere, now: 1) { _ in sealed }.isSealed)
      await model.syncNow()
      await line.holdNextKeyringRead()
      model.select(elsewhere)
      try await waitUntil("the record asked about the refused password") {
        await line.heldReadCount == 1
      }
      model.select(id)
      await model.settled()
    }
    let release = holdTheActs(of: model)
    model.pressLock()
    try await waitUntil("the seal's turn asked for") { model.actsLeft == 2 }

    switch dropped {
    case .asStale:
      try await api.replaceKeyring(with: changed)
      await line.releaseHeldRead()
    case .byAChangeAnotherDeviceBeat:
      await line.beforeNextKeyringPut { [api] in try await api.replaceKeyring(with: changed) }
      #expect(await change(model, current: "pw", new: "pw3") == false)
    }
    try await waitUntil("the password's end") { !model.hasVerifiedPassword }
    release()
    await model.settled()
    #expect(try await stored(id)?.text == "secret", "the note was sealed under the old password")
    #expect(model.lockPress == LockPress(noteID: id, failure: .couldNotLock))
    #expect(!model.hasVerifiedPassword, "the press put the dropped password back")
    model.pressLock()
    #expect(model.lockSheet == LockSheet(noteID: id))
  }

  @Test
  func afterAChangeALockPressSealsUnderTheNewPasswordWithNoSheet() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    #expect(await change(model, current: "pw", new: "pw2"))

    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress == nil }
    #expect(model.lockSheet == nil, "the session went on holding the old password")
    let blob = try #require(try await stored(id)?.blob, "the press sealed nothing")
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
  }

  @Test
  func afterARefusedCommitALockPressSealsUnderTheNewPasswordWithNoSheet() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let sealedBefore = try await noted(model, "sealed before")
    try await locked(model, id: sealedBefore)
    let id = try await noted(model, "secret")
    try await refuseWrites()
    await change(model, current: "pw", new: "pw2")
    try #require(model.hasPendingCommit)
    try await allowWrites()

    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress == nil }
    #expect(model.lockSheet == nil, "the session went on holding the old password")
    let blob = try #require(try await stored(id)?.blob, "the press sealed nothing")
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
  }

  @Test
  func aNoteLockedAfterARefusedCommitIsNotNamedAsLeftOnceTheCommitLands() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let sealedBefore = try await noted(model, "sealed before")
    try await locked(model, id: sealedBefore)
    let id = try await noted(model, "secret")
    try await refuseWrites()
    await change(model, current: "pw", new: "pw2")
    try #require(model.hasPendingCommit)
    try await allowWrites()
    try await locked(model, id: id)

    await model.syncNow()
    try #require(!model.hasPendingCommit)
    for note in [sealedBefore, id] {
      let blob = try #require(try await stored(note)?.blob)
      #expect((try? NotesCrypto.unlockLockedNote(blob, password: "pw2")) != nil)
    }
    #expect(model.attentionLine == nil, "a note on the new password is named as left on another")
  }

  @Test
  func aNoteSealedUnderTheOldPasswordThatArrivesDuringAChangeIsMovedToTheNewOne() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let arriving = try await noted(model, "arrives sealed")
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let sealedElsewhere = try NotesCrypto.sealLockedNote(
      "arrives sealed", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    await line.beforeNextKeyringPut {
      _ = try await otherStore().sealPlainNote(id: arriving, now: 1) { _ in sealedElsewhere }
    }

    #expect(await change(model, current: "pw", new: "pw2"))
    #expect(model.changeForm?.failure == nil)
    let moved = try #require(try await stored(arriving)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(moved, password: "pw2").text
        == "arrives sealed")
  }

  @Test
  func deletingTheOpenNoteClearsTheSelectionAndItsUndoGivesItBack() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "one")

    await delete(try #require(model.selectedNote), of: model)
    #expect(model.selectedNoteID == nil, "the deleted note is still the selection")
    #expect(model.notes.isEmpty)

    model.undoDelete()
    await model.settled()
    #expect(model.selectedNoteID == id, "the undo did not give the selection back")
    #expect(model.notes.map(\.id) == [id])
  }

  @Test
  func aSealedLockedRowTheSessionHasNotOpenDeletesAndItsUndoBringsItsLockBackUploadedOrNot()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let uploaded = try await noted(model, "uploaded")
    try await locked(model, id: uploaded)
    await model.syncNow()
    try #require(await api.row(uploaded) != nil, "the row never reached the server")
    let neverUploaded = try await noted(model, "never uploaded")
    try await locked(model, id: neverUploaded)
    try #require(await api.row(neverUploaded) == nil, "the row reached the server")
    #expect(!model.isOpen(uploaded), "the lock left a copy open")
    #expect(!model.isOpen(neverUploaded), "the lock left a copy open")
    var blobs: [LockedNote] = []
    for id in [uploaded, neverUploaded] {
      blobs.append(try #require(try await stored(id)?.blob))
    }

    for (id, blob) in zip([uploaded, neverUploaded], blobs) {
      await delete(try #require(model.notes.first { $0.id == id }), of: model)
      #expect(try await stored(id) == nil, "the locked row stayed")
      model.undoDelete()
      await model.settled()
      let back = try #require(try await stored(id), "the undo did not bring the locked row back")
      #expect(back.text == nil, "the restored row lost its lock")
      #expect(back.blob == blob, "the undo brought another blob back")
    }
  }

  @Test
  func anUndoOverAnotherDevicesTextSelectsTheCopyThatHoldsWhatItBroughtBack() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "typed")
    await model.syncNow()
    await delete(try #require(model.selectedNote), of: model)
    let key = try #require(try await keychain.masterKey())
    try await api.saveElsewhere(id, blob: NotesCrypto.encryptNote("theirs", id: id, key: key))
    await model.syncNow()
    try #require(try await stored(id)?.text == "theirs", "the other device's text did not arrive")

    model.undoDelete()
    await model.settled()
    let copy = try #require(
      model.notes.first { $0.id != id }, "the undo made no copy of what it brought back")
    #expect(model.selectedNoteID == copy.id, "the undo selected the other device's text")
    #expect(model.detail?.text == "typed")
  }

  /// An iPad's sheet is wider than the column: there the form hangs from the leading edge, as every password form does.
  @Test
  func theChangePasswordFormHangsFromTheLeadingEdgeOfAWideSheet() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    model.openChangeForm()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
      "the app the unit tests run in has no window scene")
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 700, height: 700)
    defer { window.isHidden = true }
    window.rootViewController = UIHostingController(rootView: ChangePasswordSheet(model: model))
    window.makeKeyAndVisible()
    var fields: [UITextField] = []
    func find(in view: UIView) {
      if let field = view as? UITextField { fields.append(field) }
      view.subviews.forEach(find)
    }
    try await waitUntil("the form's two fields") {
      window.layoutIfNeeded()
      fields = []
      find(in: window)
      return fields.count == 2
    }
    for field in fields {
      let frame = field.convert(field.bounds, to: window)
      #expect(frame.minX < 48, "the field starts at \(frame.minX) pt of a sheet of 700")
      #expect(frame.maxX <= 400, "the field ends at \(frame.maxX) pt, past the column")
    }
  }

  @Test
  func deletingAnotherNoteLeavesTheSelectionAndItsUndoMovesNone() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    let open = try await noted(model, "open")

    await delete(try #require(model.notes.first(where: { $0.id == other })), of: model)
    #expect(model.selectedNoteID == open, "a delete of another note moved the selection")

    model.select(nil)
    await model.settled()
    model.undoDelete()
    await model.settled()
    #expect(
      model.selectedNoteID == nil, "the undo selected a note whose delete had cleared no selection")
    #expect(Set(model.notes.map(\.id)) == [other, open])
  }

  @Test
  func theStandardWaitsAreTheOnesTheSpecNames() {
    #expect(Waits.standard.launchFloor == .seconds(1))
    #expect(Waits.standard.syncDelay == .seconds(2))
    #expect(Waits.standard.undoOffer == .seconds(5))
    #expect(Waits.standard.recheck == .seconds(5))
    #expect(Waits.standard.quit == .seconds(15))
    // An Undo can follow the delete's upload, so the restore over a delete the server holds is a path users meet.
    #expect(Waits.standard.undoOffer > Waits.standard.syncDelay)
  }

  @Test
  func theUndoOfferEndsItsWaitAfterItsDelete() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "one")
    await delete(try #require(model.selectedNote), of: model)

    await time.pass(Waits.standard.undoOffer - .milliseconds(1))
    #expect(model.undoOffer != nil, "the offer ended before its time, or none was made")
    await time.pass(.milliseconds(1))
    #expect(model.undoOffer == nil, "the offer stands past its time")
  }

  @Test
  func aNewNoteAsksForTheFocusUntilItIsLeft() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "one")
    #expect(model.selectedNoteID == id)
    #expect(model.focusRequest != nil, "New Note asked for no focus on the note it created")

    model.select(nil)
    await model.settled()
    #expect(model.focusRequest == nil, "the focus request outlived its note's selection")
  }

  @Test
  func newNoteClearsTheSearchAndReturnsFromThePreviewToTheEditor() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "one")
    model.searchQuery = "one"
    model.showsPreview = true
    try #require(model.showsPreview)

    await model.openNewNote()
    #expect(model.searchQuery == "", "the search would filter the new note out")
    #expect(!model.showsPreview, "the new note opened in the preview")
  }

  @Test
  func aSelectionChangeReturnsFromThePreviewToTheEditor() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let one = try await noted(model, "one")
    _ = try await noted(model, "two")
    model.showsPreview = true

    model.select(one)
    await model.settled()
    #expect(!model.showsPreview, "the next note opened in the preview")
    model.showsPreview = true
    model.select(nil)
    await model.settled()
    #expect(!model.showsPreview, "the preview outlived the selection")
  }

  @Test
  func theSearchMatchesTextWhateverItsCaseAndNeverALockedNoteEvenOpen() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let matching = try await noted(model, "Groceries for Friday")
    let other = try await noted(model, "something else")
    let sealed = try await noted(model, "groceries, sealed")
    try await locked(model, id: sealed)
    await model.openLockedNote(id: sealed)
    #expect(model.isOpen(sealed))

    model.searchQuery = "groceries"
    #expect(model.visibleNotes.map(\.id) == [matching])
    model.searchQuery = ""
    #expect(Set(model.visibleNotes.map(\.id)) == [matching, other, sealed])
  }

  @Test
  func aSecondDeviceUnlocksWithTheFirstsPasswordAndKeepsItsKey() async throws {
    defer { keychain.delete() }
    _ = try await launched()
    let second = try await device("second")
    defer { second.keychain.delete() }

    await second.model.start()
    let changesRead = await line.changesReads
    #expect(screen(second.model) == "unlock")
    #expect(unlockPrompt(second.model) == .unlockFirstDevicePrompt)

    await second.model.syncNow()
    #expect(screen(second.model) == "unlock")
    #expect(
      unlockPrompt(second.model) == .unlockFirstDevicePrompt,
      "a sync on the unlock screen changed its prompt")
    #expect(
      await line.changesReads == changesRead,
      "a sync on the unlock screen asked the server for changes")

    await second.model.unlock(with: "typo")
    #expect(formFailure(second.model) == .wrongPassword)
    #expect(screen(second.model) == "unlock")
    #expect(!second.model.hasVerifiedPassword, "a refused password was kept for the session")

    await second.model.unlock(with: "pw")
    #expect(screen(second.model) == "ready")
    #expect(formFailure(second.model) == nil)
    #expect(
      second.model.hasVerifiedPassword,
      "the password the keyring verified was not kept for the session")
    #expect(
      await second.keychain.read() == keychain.read(),
      "the second device does not hold the first one's key")
  }

  @Test
  func aKeychainReadThatFailsAtLaunchAsksForThePasswordUnderTheKeychainSentenceAndKeepsTheItem()
    async throws
  {
    defer { keychain.delete() }
    _ = try await launched()
    let saved = await keychain.read()
    guard case .key = saved else { throw DidNot("setup kept no key in the Keychain: \(saved)") }
    var refusingCopy = SecItemCalls.system
    refusingCopy.copy = { _, _ in errSecInteractionNotAllowed }
    let failing = MasterKeychain(service: keychain.service, calls: refusingCopy)
    let model = try await openModel(keychain: failing)

    await model.start()
    #expect(screen(model) == "unlock")
    #expect(unlockPrompt(model) == .unlockPasswordPrompt)
    #expect(formFailure(model) == .unlockKeychainUnreadable)
    #expect(await keychain.read() == saved, "the launch's failed read touched the Keychain item")
  }

  @Test
  func theUnlockScreenOfAnUnreadableKeychainReadsItAgainWhenTheAppBecomesActive() async throws {
    defer { keychain.delete() }
    _ = try await launched()
    let readable = OSAllocatedUnfairLock(initialState: false)
    var flakyCopy = SecItemCalls.system
    flakyCopy.copy = { query, result in
      readable.withLock { $0 }
        ? SecItemCalls.system.copy(query, &result) : errSecInteractionNotAllowed
    }
    let flaky = MasterKeychain(service: keychain.service, calls: flakyCopy)
    let model = try await openModel(keychain: flaky)
    await model.start()
    #expect(screen(model) == "unlock")

    await model.appBecameActive()
    #expect(screen(model) == "unlock", "a Keychain still locked left the unlock screen")
    #expect(formFailure(model) == .unlockKeychainUnreadable)

    let id = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: id, text: "typed before the relaunch", now: 1)
    readable.withLock { $0 = true }
    await model.appBecameActive()
    try await waitUntil("the notes screen") { screen(model) == "ready" }
    #expect(!model.hasVerifiedPassword, "the key read back holds no password")
    try await waitUntil("the sync the key read back started") { await api.row(id) != nil }
  }

  @Test
  func aLaunchThatCannotReachTheServerSaysSoUntilARecheckDoes() async throws {
    await line.set(.keyringReadsFail)
    let model = try await openModel(keychain: keychain)
    await model.start()
    #expect(screen(model) == "noConnection")
    let launchReads = await line.keyringReads

    await time.pass(Waits.standard.recheck * 2)
    #expect(
      await line.keyringReads == launchReads + 2, "each recheck asks once and begins the next")
    #expect(screen(model) == "noConnection")

    await line.set(.none)
    await time.pass(Waits.standard.recheck)
    #expect(screen(model) == "setup")
  }

  @Test
  func aServerOfAnotherFormSaysSoAtALaunchWithNoKeyAndNeverToConnect() async throws {
    await line.set(.everyPathAnswers404)
    let model = try await openModel(keychain: keychain)
    await model.start()
    let sentence: Message? = if case .noConnection(_, let says) = model.route { says } else { nil }
    try #require(
      sentence == .otherForm,
      "the launch ended on \(screen(model)), which says \(sentence?.text ?? "no sentence of a server")"
    )
    #expect(await keychain.read() == .notFound)

    await line.set(.none)
    await time.pass(Waits.standard.recheck)
    #expect(screen(model) == "setup", "the recheck did not find the server's new form")
    await line.set(.everyPathAnswers404)
    await model.beginSetup(password: "pw")
    #expect(formFailure(model) == .otherForm)
    #expect(await keychain.read() == .notFound, "a setup the server never took kept its key")
  }

  @Test
  func aServerOfAnotherFormIsSaidByEveryFormAndTakesNoKeyAndNoNote() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let lockedBefore = try await noted(model, "locked before")
    try await locked(model, id: lockedBefore)
    let id = try await noted(model, "typed before")
    await model.syncNow()
    let key = await keychain.read()
    let before = try await storedRows()
    await line.set(.everyPathAnswers404)

    await model.syncNow()
    #expect(
      model.status
        == .failed(
          "Notes couldn't sync. The server and this app are of different versions. Update the older one."
        ))
    #expect(try await storedRows() == before)

    model.openChangeForm()
    await model.changePassword(current: "pw", new: "pw2")
    #expect(model.changeForm?.failure == .otherForm)
    model.closeChangeForm()
    model.pressLock()
    try await waitUntil("the refused press's sentence") { model.lockPress?.failure != nil }
    #expect(model.lockPress?.failure == .otherForm)

    let next = try await relaunched()
    next.select(id)
    await next.settled()
    next.pressLock()
    await next.submitLockSheet(noteID: id, password: "pw")
    #expect(next.lockSheet == LockSheet(noteID: id, failure: .otherForm))
    next.lockSheetDismissed()
    next.select(lockedBefore)
    await next.settled()
    await next.openLockedNote(id: lockedBefore, password: "typo")
    #expect(next.detail == .prompt(LockedLine(failure: .otherForm)))

    #expect(try await storedRows() == before, "a request the server did not know changed a note")
    #expect(await keychain.read() == key)
    #expect(screen(model) == "ready")
  }

  @Test(arguments: StrangeDatabase.allCases)
  private func aServerOfAnotherFormIsSaidByEachFormOfUseThisServerAndTakesNoKey(
    database: StrangeDatabase
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let key = await keychain.read()
    try await open(database)
    await model.syncNow()
    model.askToUseThisServer()
    model.continueToUseThisServer(database.server)
    await line.set(.everyPathAnswers404)

    await model.useThisServer(password: "pw")
    let form = FormState(failure: .otherForm)
    #expect(
      model.serverSwitch == (database == .emptied ? .newPassword(form) : .serversPassword(form)))
    #expect(await keychain.read() == key)
  }

  @Test
  func setupThatLostTheRaceUnlocksWithTheTypedPasswordOrShowsItsRefusalOnTheUnlockScreen()
    async throws
  {
    defer { keychain.delete() }
    let typo = try await device("second")
    defer { typo.keychain.delete() }
    let right = try await device("third")
    defer { right.keychain.delete() }
    await typo.model.start()
    await right.model.start()
    try #require(screen(typo.model) == "setup")
    try #require(screen(right.model) == "setup")
    _ = try await launched()

    await typo.model.beginSetup(password: "typo")
    #expect(screen(typo.model) == "unlock")
    #expect(formFailure(typo.model) == .wrongPassword)

    await right.model.beginSetup(password: "pw")
    #expect(screen(right.model) == "ready")
    #expect(right.model.hasVerifiedPassword)
    #expect(
      await right.keychain.read() == keychain.read(),
      "the device that lost the race does not hold the first one's key")
    #expect(try await keyringVersion() == 1, "the setup that lost the race wrote the keyring")
  }

  @Test
  func setupWithTheServerOutOfReachSaysToConnectAndKeepsNoKey() async throws {
    defer { keychain.delete() }
    await line.set(.keyringPutNeverArrives)
    let model = try await openModel(keychain: keychain)
    await model.start()

    await model.beginSetup(password: "pw")
    #expect(formFailure(model) == .noConnection)
    #expect(screen(model) == "setup")
    #expect(await keychain.read() == .notFound, "a setup the server never took kept its key")
    #expect(!model.hasVerifiedPassword)
  }

  @Test
  func aOneCharacterPasswordSetsUp() async throws {
    defer { keychain.delete() }
    _ = try await launched(password: "a")
  }

  @Test
  func aSameSelectionAssignedAgainIsNoLeave() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "typed")
    let asked = try #require(model.focusRequest, "New Note asked for no focus")

    model.select(id)
    await model.settled()
    #expect(model.focusRequest == asked, "assigning the selection again took the focus request")
  }

  @Test
  func aRefusedEditsSentenceStandsUnderTheNoteAndLeavesTheAttentionLineToTheOffer() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let open = try await noted(model, "open")
    let gone = try await noted(model, "gone")
    model.select(open)
    await model.settled()
    await delete(try #require(model.notes.first { $0.id == gone }), of: model)
    try #require(model.undoOffer != nil, "the delete offered no undo")
    try await refuseWrites()

    try await edit("typed more", into: open, of: model)
    #expect(model.noteStoreFailure == Message.couldNotEdit)
    #expect(
      model.attentionLine == .undoOffer,
      "the refused edit's sentence stood in the attention line under its own note")
  }

  @Test
  func aSetupWhoseRecheckCannotReachTheServerSaysSo() async throws {
    defer { keychain.delete() }
    let second = try await device("second")
    defer { second.keychain.delete() }
    await second.model.start()
    try #require(screen(second.model) == "setup")
    _ = try await launched()
    // The read before the put finds the password made since, and the one behind it, which names the next screen, no server
    await line.beforeKeyringRead(after: 1) { [line] in await line.set(.keyringReadsFail) }

    await second.model.beginSetup(password: "pw")
    #expect(screen(second.model) == "noConnection", "the setup ended on \(screen(second.model))")
  }

  @Test
  func aSetupThatLandsSaysNothingOfTheAttemptThatFailed() async throws {
    defer { keychain.delete() }
    await line.set(.keyringPutNeverArrives)
    let model = try await openModel(keychain: keychain)
    await model.start()
    await model.beginSetup(password: "pw")
    try #require(formFailure(model) == .noConnection, "the failed setup said something else")

    await line.set(.none)
    await model.beginSetup(password: "pw")
    #expect(screen(model) == "ready")
    #expect(formFailure(model) == nil, "a setup that landed kept the last attempt's sentence")
  }

  @Test
  func aSessionOpenedByUnlockSealsWithThePasswordItWasUnlockedWith() async throws {
    defer { keychain.delete() }
    let first = try await launched()
    let id = try await noted(first, "secret")
    await first.syncNow()
    let second = try await device("second")
    defer { second.keychain.delete() }
    await second.model.start()
    await second.model.unlock(with: "pw")
    try #require(
      screen(second.model) == "ready", "the second device ended on \(screen(second.model))")
    second.model.select(id)
    await second.model.settled()

    second.model.pressLock()
    try await waitUntil("the seal") {
      second.model.selectedNote?.isLocked == true || second.model.lockSheet != nil
    }
    #expect(
      second.model.lockSheet == nil,
      "the session unlocked with a password asked for one to seal with")
  }

  @Test
  func aChangePressedWhileOneRunsStartsNothing() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await line.holdNextKeyringRead()
    model.openChangeForm()
    let first = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change at its read") { await line.heldReadCount > 0 }

    await model.changePassword(current: "pw", new: "pw3")
    #expect(model.changeForm?.isWorking == true, "the second press ended the first change")
    await line.releaseHeldRead()
    await first.value
    #expect(model.changeForm?.isShown == false, "the first change did not finish")
    let blob = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
  }

  @Test(arguments: LaterForm.allCases)
  func aLockedRowThisBuildCannotReadIsLeftAndNamedAndTheChangeGoesThrough(form: LaterForm)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let future = try await noted(model, "from a newer build")
    let unreadable = try await rowLockedByALaterBuild(
      future, text: "from a newer build", form: form)
    let id = try await noted(model, "secret")
    try await locked(model, id: id)

    #expect(await change(model, current: "pw", new: "pw2"))
    let left = try #require(try await stored(future))
    #expect(
      model.attentionLine
        == .leftNotes(
          form == .unknownFormatByte
            ? LeftNotes(ofALaterForm: [left.updatedAt]) : LeftNotes(ofAKnownForm: [left.updatedAt])),
      "the row this build cannot read is not named")
    #expect(
      try await stored(future)?.blob == unreadable, "the row this build cannot read was written")
    let moved = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(moved, password: "pw2").text == "secret")

    // The screen showed its text before that lock, so the first press asks
    await delete(try #require(model.notes.first { $0.id == future }), of: model)
    try #require(model.attentionLine == .changedBeforeDelete)
    await delete(try #require(model.notes.first { $0.id == future }), of: model)
    #expect(model.attentionLine == .undoOffer, "a note that is gone is named")
    model.undoDelete()
    await model.settled()
    #expect(
      model.attentionLine
        == .leftNotes(
          form == .unknownFormatByte
            ? LeftNotes(ofALaterForm: [left.updatedAt]) : LeftNotes(ofAKnownForm: [left.updatedAt])),
      "the note that is back is not named")
  }

  @Test
  func aChangeMovesTheRowTheStoreHoldsNotTheTextOfACopysEarlierBlob() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "typed here")
    try await locked(model, id: id)
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))
    let sealed = try #require(try await stored(id)?.blob)
    let elsewhere = try NotesCrypto.sealLockedNote(
      "edited elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(
      try await otherStore().rewrapLockedBlobs([
        BlobChange(id: id, expected: sealed, blob: elsewhere)
      ]).map(\.id) == [id])

    #expect(await change(model, current: "pw", new: "pw2"))
    let moved = try #require(try await stored(id)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(moved, password: "pw2").text == "edited elsewhere",
      "the change sealed a stale copy's text over another device's edit")
  }

  /// The pull writes the other device's edit as the change sends its keyring, and the sync has not closed the copy yet.
  @Test
  func whatIsTypedOnAStaleCopyLeavesAnotherDevicesEditThatAChangeMovedInALockedCopy() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "typed here")
    let sealed = try #require(try await stored(id)?.blob)
    let elsewhere = try NotesCrypto.sealLockedNote(
      "edited elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    await line.beforeNextKeyringPut {
      _ = try await otherStore().rewrapLockedBlobs([
        BlobChange(id: id, expected: sealed, blob: elsewhere)
      ])
    }

    #expect(await change(model, current: "pw", new: "pw2"))
    try #require(model.isOpen(id), "the copy was closed before the key")
    try await edit("typed here, and on", into: id, of: model)
    let blob = try #require(try await stored(id)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "typed here, and on",
      "the key took the note back to the old password")
    let copy = try #require(try await storedRows().first { $0.id != id }?.blob)
    #expect(copy.isConflictCopy)
    #expect(try NotesCrypto.unlockLockedNote(copy, password: "pw2").text == "edited elsewhere")
  }

  @Test
  func aNoteOpenedWhileAChangeRunsGoesOnTakingEditsUnderTheNewPassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the record's new password") { await line.heldPutCount == 1 }
    await model.openLockedNote(id: id)
    try #require(model.isOpen(id))

    await line.releaseHeldPut()
    #expect(await attempt.value)
    try await edit("secret, typed on", into: id, of: model)
    #expect(model.isOpen(id), "the first edit after the change closed the note")
    let blob = try #require(try await stored(id)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret, typed on")
  }

  @Test
  func aChangeThatMovesANoteEndsTheSentenceOfAnEarlierAttemptOnIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.openLockedNote(id: id, password: "typo")
    #expect(model.detail?.lockedLine?.failure == .wrongPassword)
    try #require(model.detail?.lockedLine?.failure == .wrongPassword, "the typo left no sentence")

    #expect(await change(model, current: "pw", new: "pw2"))
    #expect(
      model.detail == .lockedLook(LockedLine()),
      "a change that moved the note kept the earlier attempt's sentence")
  }

  /// Another device locked the note under the password that this device changes to.
  @Test
  func aChangeToThePasswordOfTheSelectedNoteEndsItsPromptAndOpensIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    let sealed = try NotesCrypto.sealLockedNote(
      "secret", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealed }.isSealed)
    await model.syncNow()
    try await waitUntil("the refused open by itself") {
      model.detail?.lockedLine?.failure == .lockedWithAnotherPassword
    }

    #expect(await change(model, current: "pw", new: "pw2"))
    try #require(model.detail?.lockedLine?.failure == nil)
    try await waitUntil("the note open") { model.isOpen(id) }
  }

  /// The selected note as another device locked it under "pw2", with the prompt that the session's own password brought.
  private func notePromptedForTheNextPassword(_ model: AppModel) async throws -> String {
    let id = try await noted(model, "secret")
    let sealed = try NotesCrypto.sealLockedNote(
      "secret", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealed }.isSealed)
    await model.syncNow()
    try await waitUntil("the prompt, and the end of its look at the record") {
      model.detail == .prompt(LockedLine(failure: .lockedWithAnotherPassword))
        && model.besideTheActsLeft == 0
    }
    return id
  }

  /// The typo is tried once the session holds the new password, and its look at the record comes back only as the change,
  /// which found the note to open under that password already, has ended.
  @Test
  func aTypoOnItsWayAsAChangeEndsWhoseNewPasswordOpensTheNoteIsSaidOverItsField() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await notePromptedForTheNextPassword(model)
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the record's new password") { await line.heldPutCount == 1 }
    await derivations.close()
    await line.releaseHeldPut()
    try await waitUntil("the settle's derivation") { await derivations.heldCount == 1 }
    let open = Task { await model.openLockedNote(id: id, password: "typo") }
    try await waitUntil("the typo's derivation") { await derivations.heldCount == 2 }
    await line.holdNextKeyringRead()
    await derivations.open()
    try await waitUntil("the refused typo's look at the record") { await line.heldReadCount == 1 }
    #expect(await attempt.value)

    await line.releaseHeldRead()
    await open.value
    #expect(model.detail == .prompt(LockedLine(failure: .wrongPassword)))
    await model.openLockedNote(id: id, password: "pw2")
    #expect(model.detail == .copy(text: "secret"))
  }

  /// The settle has read the row, and derives as the other blob comes into it.
  @Test
  func aNoteGivenAnotherLockAsAChangeFindsItOnItsNewPasswordKeepsItsPromptAndIsNamed() async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await notePromptedForTheNextPassword(model)
    await model.openLockedNote(id: id, password: "typo")
    let prompt = Detail.prompt(LockedLine(failure: .wrongPassword))
    try #require(model.detail == prompt)
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the record's new password") { await line.heldPutCount == 1 }
    await derivations.close()
    await line.releaseHeldPut()
    try await waitUntil("the settle's derivation") { await derivations.heldCount == 1 }
    let theirs = try await replaceTheRow(
      of: id, with: "from elsewhere", under: "another password 12")
    await derivations.open()
    #expect(await attempt.value)
    try await waitUntil("the end of an open, where one began") { model.besideTheActsLeft == 0 }

    #expect(model.detail == prompt, "the prompt of the other lock was taken away")
    let row = try #require(try await stored(id))
    #expect(row.blob == theirs)
    #expect(model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [row.updatedAt])))
  }

  /// The prompt with its sentence stands, so a password that is being typed under it stays.
  @Test
  func aChangeThatLeavesTheSelectedNoteLeavesItsPromptAndWhatItsLastOpenSaid() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    model.select(left.id)
    try await waitUntil("the refused open by itself") {
      model.detail?.lockedLine?.failure == .lockedWithAnotherPassword
    }
    await model.openLockedNote(id: left.id, password: "typo")
    try #require(model.detail?.isPrompt == true)
    try #require(model.detail?.lockedLine?.failure == .wrongPassword)

    #expect(await change(model, current: "pw2", new: "pw3"))
    try await waitUntil("the end of an open, where one began") {
      if case .opening = model.detail { false } else { true }
    }
    #expect(model.detail?.isPrompt == true)
    #expect(model.detail?.lockedLine?.failure == .wrongPassword)
  }

  /// The commit does not know the note, so the open that begins as it landed is refused until the settle moved the note.
  @Test
  func theOpenNoteThatArrivesLockedDuringAChangeOpensOnceTheSettleMovedItWithNoSentence()
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "arrives sealed")
    let sealed = try NotesCrypto.sealLockedNote(
      "arrives sealed", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    await line.beforeNextKeyringPut {
      _ = try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealed }
    }

    #expect(await change(model, current: "pw", new: "pw2"))
    try await waitUntil("the open's end") {
      model.isOpen(id) || model.detail?.lockedLine?.failure != nil
    }
    #expect(
      model.detail == .copy(text: "arrives sealed"),
      "the detail stands with \(model.detail?.lockedLine?.failure?.text ?? "no sentence")")
  }

  /// The note is moved to the new password, as the change moves it, before the turn of an open whose key was derived under
  /// the old one.
  @Test(arguments: [false, true])
  func anOpenThatAChangeOfThisDeviceOvertakesOpensTheNoteItMoved(isTyped: Bool) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let old = try #require(try await stored(id)?.blob)
    let moved = try NotesCrypto.sealLockedNote(
      "secret", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    let release = holdTheActs(of: model)
    let open = Task {
      if isTyped {
        await model.openLockedNote(id: id, password: "pw")
      } else {
        await model.openLockedNote(id: id)
      }
    }
    try await waitUntil("the open's turn asked for") { model.actsLeft == 2 }
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the commit's turn asked for") { model.actsLeft == 3 }
    _ = try await otherStore().rewrapLockedBlobs([BlobChange(id: id, expected: old, blob: moved)])

    release()
    await open.value
    #expect(
      model.detail == .copy(text: "secret"),
      "the detail stands with \(model.detail?.lockedLine?.failure?.text ?? "no sentence")")
    #expect(await attempt.value)
    #expect(model.hasVerifiedPassword)
    #expect(model.attentionLine == nil)
  }

  /// The note was locked elsewhere under the password that this device's change takes the record to, so no write moves its
  /// row: the open's own look alone finds that the session holds another password by its turn.
  @Test
  func anOpenRefusedUnderThePasswordOfBeforeAChangeTriesTheOneTheSessionHolds() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    _ = try await otherStore().rewrapLockedBlobs([
      BlobChange(
        id: id, expected: try #require(try await stored(id)?.blob),
        blob: try NotesCrypto.sealLockedNote(
          "from elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw2")))
    ])
    let release = holdTheActs(of: model)
    let open = Task { await model.openLockedNote(id: id) }
    try await waitUntil("the open's turn asked for") { model.actsLeft == 2 }
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the commit's turn asked for") { model.actsLeft == 3 }
    release()
    await open.value
    #expect(
      model.detail == .copy(text: "from elsewhere"),
      "the detail stands with \(model.detail?.lockedLine?.failure?.text ?? "no sentence")")
    _ = await attempt.value
  }

  /// The change gives the session its new password and asks for its commit behind the open's turn, so the row stands still at
  /// that turn and moves right after it.
  @Test(arguments: [nil, "pw", "pw2"])
  func anOpenWhoseTurnComesBetweenAChangesPasswordAndItsCommitOpensTheNote(typed: Password?)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let release = holdTheActs(of: model)
    let open = Task {
      if let typed {
        await model.openLockedNote(id: id, password: typed)
      } else {
        await model.openLockedNote(id: id)
      }
    }
    try await waitUntil("the open's turn asked for") { model.actsLeft == 2 }
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the commit's turn asked for") { model.actsLeft == 3 }

    release()
    await open.value
    #expect(await attempt.value)
    #expect(
      model.detail == .copy(text: "secret"),
      "the detail stands with \(model.detail?.lockedLine?.failure?.text ?? "no sentence")")
    let blob = try #require(try await stored(id)?.blob)
    #expect((try? NotesCrypto.unlockLockedNote(blob, password: "pw2").text) == "secret")
  }

  /// The press reads the record that this device's change has just written, and ends once the session has that password.
  @Test
  func aLockPressThatThisDevicesChangeOvertakesTellsOfNoOtherDevice() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "plain")
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the record's new password") { await line.heldPutCount == 1 }
    let release = holdTheActs(of: model)
    model.pressLock()
    try await waitUntil("the refused press's turn asked for") { model.actsLeft == 2 }
    await line.releaseHeldPut()
    try await waitUntil("the commit's turn asked for") { model.actsLeft == 3 }

    release()
    #expect(await attempt.value)
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(model.lockSheet == nil)
    #expect(model.lockPress == LockPress(noteID: id, failure: .couldNotLock))
    #expect(model.hasVerifiedPassword)
  }

  /// The server has taken the change, and the device does not know it yet.
  @Test
  func aLockPressThatEndsBeforeTheAnswerOfThisDevicesChangeTellsOfNoOtherDevice() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "plain")
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the record's new password") { await line.heldPutCount == 1 }

    model.pressLock()
    try await waitUntil("the press's end") {
      model.lockPress?.isWorking != true
    }
    #expect(model.lockSheet == nil)
    #expect(model.lockPress == LockPress(noteID: id, failure: .couldNotLock))
    #expect(model.hasVerifiedPassword)
    await line.releaseHeldPut()
    #expect(await attempt.value)
    try await locked(model, id: id)
  }

  enum SaidBeforeTheAnswer: CaseIterable {
    case byALockPress
    case byAnOpen
    /// The prompt stood as the change was pressed, over a note that has a password of its own.
    case byAnOpenBeforeTheChange
  }

  /// The answer that this device's change waits for says that another device's came first, and the form is closed.
  @Test(arguments: SaidBeforeTheAnswer.allCases)
  func theAnswerOfABeatenChangeSaysWhatThePressBeforeItLeftUnsaid(said: SaidBeforeTheAnswer)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    let id = said == .byALockPress ? try await noted(model, "plain") : left.id
    let masterKey = try #require(try await keychain.masterKey())
    let theirs = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "theirs 12")
    let prompt = Detail.prompt(LockedLine(failure: .lockedWithAnotherPassword))
    if said == .byAnOpenBeforeTheChange {
      model.select(id)
      try await waitUntil("the prompt, and the end of its look at the record") {
        model.detail == prompt && model.besideTheActsLeft == 0
      }
    }
    await line.beforeNextKeyringPut { try await api.replaceKeyring(with: theirs) }
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await model.changePassword(current: "pw2", new: "pw3") }
    try await waitUntil("the answer on its way") { await line.heldPutCount == 1 }
    switch said {
    case .byALockPress:
      model.pressLock()
      try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
      try #require(model.lockPress == LockPress(noteID: id, failure: .couldNotLock))
    case .byAnOpen:
      let log = SystemLog(of: "session")
      model.select(id)
      try await waitForTheRecordsRefusal(of: id, in: log)
      try #require(model.detail == prompt)
      try #require(model.hasVerifiedPassword)
    case .byAnOpenBeforeTheChange:
      break
    }

    await line.releaseHeldPut()
    await attempt.value
    try await waitUntil("the end of an open's look at the record") { model.besideTheActsLeft == 0 }
    #expect(!model.hasVerifiedPassword)
    switch said {
    case .byALockPress:
      #expect(model.lockPress == LockPress(noteID: id, failure: .changedElsewhere))
    case .byAnOpen:
      #expect(model.detail == .prompt(LockedLine(failure: .changedElsewhere)))
    case .byAnOpenBeforeTheChange:
      #expect(model.detail == prompt, "the prompt asks for a password that the note refuses")
    }
  }

  /// Another device changed the password first, and this device's own change ends with no word of who was first.
  @Test
  func aRefusalFoundAsAChangeWasUnansweredCountsOnceThatChangeHasFailed() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    let masterKey = try #require(try await keychain.masterKey())
    let theirs = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "theirs 12")
    let (held, goesOn) = AsyncStream.makeStream(of: Void.self)
    await line.beforeNextKeyringPut {
      try await api.replaceKeyring(with: theirs)
      for await _ in held {}
    }
    let attempt = Task { await change(model, current: "pw2", new: "pw3") }
    try await waitUntil("the other device's password") {
      guard case .present(let keyring) = try await api.keyring().keyring else { return false }
      return keyring.blob == theirs
    }
    let log = SystemLog(of: "session")
    model.select(left.id)
    try await waitForTheRecordsRefusal(of: left.id, in: log)
    try #require(model.detail == .prompt(LockedLine(failure: .lockedWithAnotherPassword)))
    try #require(model.hasVerifiedPassword)

    await line.set(.keyringPutNeverArrives)
    goesOn.finish()
    #expect(await attempt.value == false)
    try #require(model.changeForm?.failure == .noConnection)
    try await waitUntil("the end of the open's look at the record") { model.besideTheActsLeft == 0 }
    #expect(!model.hasVerifiedPassword)
    #expect(model.detail == .prompt(LockedLine(failure: .lockedWithAnotherPassword)))
  }

  enum PlaceOfARefusal: CaseIterable {
    case atAnOpensPrompt
    case atAnOpenUnderATypedPassword
    case atALockPress
    /// The press comes to its end only once the change has ended.
    case atALockPressWhoseTurnComesLater
  }

  /// The server took this device's change, its answer was lost, and the record cannot be read: nobody knows whose change the
  /// record refuses the password for.
  @Test(arguments: PlaceOfARefusal.allCases)
  func aPasswordRefusedBehindAChangeWhoseAnswerWasLostIsDroppedWithNoWordOfAnotherDevice(
    _ place: PlaceOfARefusal
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    let plain = try await noted(model, "plain")
    if place == .atAnOpenUnderATypedPassword {
      // The prompt's own look at the record is over before the change
      model.select(left.id)
      try await waitUntil("the prompt, and the end of its look at the record") {
        model.detail == .prompt(LockedLine(failure: .lockedWithAnotherPassword))
          && model.besideTheActsLeft == 0
      }
    }
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw2", new: "pw3") }
    try await waitUntil("the record's new password") { await line.heldPutCount == 1 }

    var release: (() -> Void)?
    switch place {
    case .atAnOpensPrompt:
      let log = SystemLog(of: "session")
      model.select(left.id)
      try await waitForTheRecordsRefusal(of: left.id, in: log)
    case .atAnOpenUnderATypedPassword:
      await model.openLockedNote(id: left.id, password: "another password 12")
      try #require(model.detail == .copy(text: "sealed elsewhere"))
    case .atALockPress:
      model.pressLock()
      try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    case .atALockPressWhoseTurnComesLater:
      release = holdTheActs(of: model)
      model.pressLock()
      try await waitUntil("the refused press's turn asked for") { model.actsLeft == 2 }
    }
    try #require(model.hasVerifiedPassword)

    await line.set(.connectionIsLost)
    await line.releaseHeldPut()
    #expect(await attempt.value == false)
    try #require(model.changeForm?.failure == .noConnection)
    release?()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    await model.settled()
    try await waitUntil("the end of a look at the record") { model.besideTheActsLeft == 0 }
    #expect(!model.hasVerifiedPassword, "the session keeps a password that the record refuses")
    #expect(model.lockSheet == nil)
    switch place {
    case .atAnOpensPrompt:
      #expect(model.detail == .prompt(LockedLine(failure: .lockedWithAnotherPassword)))
    case .atAnOpenUnderATypedPassword:
      #expect(model.detail == .copy(text: "sealed elsewhere"))
    case .atALockPress, .atALockPressWhoseTurnComesLater:
      #expect(model.lockPress == LockPress(noteID: plain, failure: .couldNotLock))
    }
  }

  /// This device's change ended with its answer lost and no read of the record, so the record may hold it: a refusal names no
  /// device until the record has opened under the session's password once more.
  @Test(arguments: [false, true])
  func
    aLockPressRefusedAfterAChangeWhoseAnswerWasLostNamesAnotherDeviceOnlyOnceTheRecordOpenedAgain(
      opensAgain: Bool
    ) async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let first = try await noted(model, "first")
    let second = try await noted(model, "second")
    await line.beforeNextKeyringPut { [api, line] in
      if !opensAgain {
        guard case .present(let keyring) = try await api.keyring().keyring else { return }
        try await api.replaceKeyring(
          with: NotesCrypto.changePassword(
            ofKeyring: keyring.blob, currentPassword: "pw", newPassword: "pw2"))
      }
      await line.set(.connectionIsLost)
    }
    #expect(await change(model, current: "pw", new: "pw2") == false)
    try #require(model.hasVerifiedPassword)
    await line.set(.none)
    if opensAgain {
      model.select(first)
      try await locked(model, id: first)
      let masterKey = try #require(try await keychain.masterKey())
      try await api.replaceKeyring(
        with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "theirs 12"))
      model.select(second)
    }

    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    await model.settled()
    #expect(!model.hasVerifiedPassword)
    if opensAgain {
      #expect(model.lockSheet == LockSheet(noteID: second, failure: .changedElsewhere))
    } else {
      #expect(model.lockSheet == nil, "another device was named for this device's own change")
      #expect(model.lockPress == LockPress(noteID: second, failure: .couldNotLock))
    }
  }

  /// The press's look at the record finds the password that another device had given it, and has its turn once this device's
  /// change has given it the session's password again.
  @Test
  func aLockPressRefusedBeforeAChangeBackToTheSessionsPasswordKeepsIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await leftByAChange(model)
    let id = try await noted(model, "plain")
    let masterKey = try #require(try await keychain.masterKey())
    try await api.replaceKeyring(
      with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "theirs 12"))
    await line.holdNextKeyringPut()
    let attempt = Task { await change(model, current: "theirs 12", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount == 1 }
    let release = holdTheActs(of: model)
    model.pressLock()
    try await waitUntil("the refused press's turn asked for") { model.actsLeft == 2 }
    await line.releaseHeldPut()
    try await waitUntil("the commit's turn asked for") { model.actsLeft == 3 }

    release()
    #expect(await attempt.value)
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    await model.settled()
    #expect(model.hasVerifiedPassword, "the password the record had just taken was dropped")
    #expect(model.lockSheet == nil)
    #expect(model.lockPress == LockPress(noteID: id, failure: .couldNotLock))
  }

  @Test
  func aRefusalFoundAsAChangeWasOnItsWayBackToTheSessionsPasswordKeepsIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    let masterKey = try #require(try await keychain.masterKey())
    try await api.replaceKeyring(
      with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "theirs 12"))
    let (held, goesOn) = AsyncStream.makeStream(of: Void.self)
    let (sent, isSent) = AsyncStream.makeStream(of: Void.self)
    await line.beforeNextKeyringPut {
      isSent.finish()
      for await _ in held {}
    }
    let attempt = Task { await change(model, current: "theirs 12", new: "pw2") }
    for await _ in sent {}
    let log = SystemLog(of: "session")
    model.select(left.id)
    try await waitForTheRecordsRefusal(of: left.id, in: log)

    goesOn.finish()
    #expect(await attempt.value)
    try await waitUntil("the end of the open's look at the record") { model.besideTheActsLeft == 0 }
    #expect(model.hasVerifiedPassword, "the password the record had just taken was dropped")
    #expect(model.detail == .prompt(LockedLine(failure: .lockedWithAnotherPassword)))
  }

  /// The look at the record that an open of `id` leaves beside its prompt has the answer that the record refuses the
  /// password.
  private func waitForTheRecordsRefusal(of id: String, in log: SystemLog) async throws {
    _ = try await log.lines(with: "the record's refusal") {
      $0.contains("the record refuses the password that did not open note \(id)")
    }
  }

  /// This device's change has its answer, and still moves the notes as another device changes the password once more.
  @Test
  func aLockPressAfterTheAnswerOfThisDevicesChangeTellsOfTheNextOneOnAnotherDevice() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await leftByAChange(model)
    let id = try await noted(model, "plain")
    let masterKey = try #require(try await keychain.masterKey())
    let theirs = try NotesCrypto.makeKeyring(masterKey: masterKey, password: "theirs 12")
    let release = holdTheActs(of: model)
    let attempt = Task { await model.changePassword(current: "pw2", new: "pw3") }
    try await waitUntil("the commit in the acts") { model.actsLeft == 2 }
    try await api.replaceKeyring(with: theirs)
    model.pressLock()
    try await waitUntil("the press's end in the acts") { model.actsLeft == 3 }

    release()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(model.lockSheet == LockSheet(noteID: id, failure: .changedElsewhere))
    await attempt.value
  }

  /// The note is under an earlier password. The line that says how the open ended is waited for in its category, and what
  /// was typed is looked for in every one.
  @Test(arguments: [true, false])
  func theEndOfAnOpenIsLoggedWithoutWhatWasTyped(theRecordTakesIt: Bool) async throws {
    defer { keychain.delete() }
    let accounts = UUID().uuidString
    _ = try await launched(password: Password(accounts))
    let id = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: id, text: "sealed before", now: 1)
    let earlier = try NotesCrypto.sealLockedNote(
      "sealed before", key: NotesCrypto.makeLockedNoteKey(password: "an earlier password"))
    try #require(
      try await otherStore().sealPlainNote(id: id, now: 1) { _ in earlier }.isSealed)
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    try #require(model.detail == .prompt(LockedLine()))

    let logs = ["session", "store", "sync", "keychain"].map { SystemLog(of: $0) }
    let typed = theRecordTakesIt ? accounts : UUID().uuidString
    await model.openLockedNote(id: id, password: Password(typed))
    try #require(
      model.detail
        == .prompt(
          LockedLine(failure: theRecordTakesIt ? .lockedWithAnotherPassword : .wrongPassword)))
    try #require(model.hasVerifiedPassword == theRecordTakesIt)
    let ended = try await logs[0].lines(with: "the end of the open") {
      $0.hasPrefix("the open of note \(id) ended ")
    }
    var lines = ended
    for log in logs { lines += try await log.linesSoFar() }
    #expect(!lines.contains { $0.contains(typed) }, "a line of the log holds what was typed")
    let end = theRecordTakesIt ? "refused" : "wrongPassword"
    #expect(ended.contains("the open of note \(id) ended \(end)"))
  }

  /// The note's own password opens it and the session's does not: either way the record is asked about the session's.
  @Test(arguments: [false, true])
  func anOpenThatEndsBeforeTheAnswerOfThisDevicesChangeTellsOfNoOtherDevice(isTyped: Bool)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw2", new: "pw3") }
    try await waitUntil("the record's new password") { await line.heldPutCount == 1 }

    let log = SystemLog(of: "session")
    model.select(left.id)
    try await waitForTheRecordsRefusal(of: left.id, in: log)
    #expect(model.detail?.lockedLine?.failure == .lockedWithAnotherPassword)
    #expect(model.hasVerifiedPassword)
    if isTyped {
      await model.openLockedNote(id: left.id, password: "another password 12")
      #expect(model.detail == .copy(text: "sealed elsewhere"))
      #expect(model.hasVerifiedPassword)
    }
    await line.releaseHeldPut()
    #expect(await attempt.value)
    try await waitUntil("the end of the open's look at the record") { model.besideTheActsLeft == 0 }
    #expect(
      model.detail
        == (isTyped
          ? .copy(text: "sealed elsewhere")
          : .prompt(LockedLine(failure: .lockedWithAnotherPassword))))
    #expect(model.hasVerifiedPassword)
    #expect(
      model.attentionLine == (isTyped ? nil : .leftNotes(LeftNotes(ofAKnownForm: [left.updatedAt])))
    )
  }

  /// The new password is typed for the note while the change to it runs, so the note refuses it, and the look at the record
  /// comes back only once the commit has moved the note.
  @Test
  func aPasswordTypedAsTheChangeToItMovesTheNoteOpensIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the record's new password") { await line.heldPutCount == 1 }
    await line.holdNextKeyringRead()
    let open = Task { await model.openLockedNote(id: id, password: "pw2") }
    try await waitUntil("the refused open's look at the record") { await line.heldReadCount == 1 }
    await line.releaseHeldPut()
    #expect(await attempt.value)

    await line.releaseHeldRead()
    await open.value
    #expect(
      model.detail == .copy(text: "secret"),
      "the detail stands with \(model.detail?.lockedLine?.failure?.text ?? "no sentence")")
  }

  /// A note under a password of its own opens under it as this device's change takes the record to another: the look at the
  /// record refuses the password from before the change, and the session holds the new one by the open's turn.
  @Test
  func aNoteOpenedUnderItsOwnPasswordAsAChangeEndsIsMovedToTheNewOne() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "sealed elsewhere")
    let sealed = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "another password 12"))
    try #require(
      try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealed }.isSealed)
    await model.syncNow()
    try await waitUntil("the refused open by itself") {
      model.detail?.lockedLine?.failure == .lockedWithAnotherPassword
    }
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the record's new password") { await line.heldPutCount == 1 }
    await line.holdNextKeyringRead()
    let open = Task { await model.openLockedNote(id: id, password: "another password 12") }
    try await waitUntil("the open's look at the record") { await line.heldReadCount == 1 }
    await line.releaseHeldPut()
    #expect(await attempt.value)

    await line.releaseHeldRead()
    await open.value
    #expect(model.detail == .copy(text: "sealed elsewhere"))
    let blob = try #require(try await stored(id)?.blob)
    #expect(
      (try? NotesCrypto.unlockLockedNote(blob, password: "pw2").text) == "sealed elsewhere",
      "the opened note stays on a password that the session does not hold")
    #expect(model.attentionLine == nil)
  }

  /// The open of a left note under the session's password is refused, and its look at the record comes back only once this
  /// device has changed the password.
  @Test
  func aRecordThatRefusesThePasswordOfBeforeAChangeOfThisDeviceTellsOfNoOtherDevice() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    await line.holdNextKeyringRead()
    model.select(left.id)
    try await waitUntil("the open's read of the record") { await line.heldReadCount == 1 }
    try #require(model.detail?.lockedLine?.failure == .lockedWithAnotherPassword)
    #expect(await change(model, current: "pw2", new: "pw3"))
    try await waitUntil("the open after the change") {
      model.detail?.lockedLine?.failure == .lockedWithAnotherPassword
    }

    await line.releaseHeldRead()
    try await waitUntil("the end of each open's look at the record") {
      model.besideTheActsLeft == 0
    }
    #expect(model.detail?.lockedLine?.failure == .lockedWithAnotherPassword)
    #expect(model.hasVerifiedPassword)
  }

  @Test
  func aFinishedChangeLeavesANoteSealedMeanwhileOnTheJustSealedLook() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")

    #expect(try await changeSealingMeanwhile(model))
    model.select(nil)
    await model.settled()
    model.select(id)
    await model.settled()
    #expect(
      model.detail == .lockedLook(LockedLine()),
      "the change left the note this session sealed meanwhile to open by itself")
  }

  @Test
  func aSettleWriteThatLandsNamesNoNote() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "secret")

    #expect(try await changeSealingMeanwhile(model))
    #expect(model.attentionLine == nil, "the settle's write that landed named the note as left")
  }

  @Test
  func aSessionEndsOnceAPasswordChangeHasMovedEachLockedNote() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    var arriving: [String] = []
    for n in 1...5 {
      arriving.append(try await noted(model, "arrives \(n)"))
    }
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    for row in arriving {
      let sealed = try NotesCrypto.sealLockedNote(
        "arrives", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
      try #require(try await otherStore().sealPlainNote(id: row, now: 1) { _ in sealed }.isSealed)
    }
    keychain.delete()

    await line.releaseHeldPut()
    await model.syncNow()
    await attempt.value
    try #require(screen(model) == "unlock", "the session did not end")
    for row in [id] + arriving {
      let blob = try #require(try await stored(row)?.blob)
      #expect(
        (try? NotesCrypto.unlockLockedNote(blob, password: "pw2")) != nil,
        "the session's end left a note on the old password, and nothing says so")
    }
  }

  /// The row is given another lock as the settle would write it, once.
  @Test
  func aNoteThatMovesOnceWhileAChangeSettlesItIsMovedToTheNewPassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let arriving = try await noted(model, "arrives sealed")
    let key = try NotesCrypto.makeLockedNoteKey(password: "pw")
    let sealed = try NotesCrypto.sealLockedNote("arrives sealed", key: key)
    let moved = try NotesCrypto.sealLockedNote("moved elsewhere", key: key)
    await line.beforeNextKeyringPut {
      _ = try await otherStore().sealPlainNote(id: arriving, now: 1) { _ in sealed }
    }
    let movedBytes = "X'" + moved.bytes.map { paddedHex(Int($0), 2) }.joined() + "'"
    try await exec(
      """
      CREATE TRIGGER move_once BEFORE UPDATE ON notes
        WHEN OLD.id = '\(arriving)' AND OLD.blob IS NOT NULL AND OLD.blob != \(movedBytes) BEGIN
        UPDATE notes SET blob = \(movedBytes) WHERE id = OLD.id;
        SELECT RAISE(IGNORE);
      END
      """)

    #expect(await change(model, current: "pw", new: "pw2"))
    try await exec("DROP TRIGGER move_once")
    let blob = try #require(try await stored(arriving)?.blob)
    #expect(
      (try? NotesCrypto.unlockLockedNote(blob, password: "pw2").text) == "moved elsewhere",
      "the note stays on the old password")
    #expect(model.attentionLine == nil)
  }

  /// The row is given another lock each time the settle would write it.
  @Test
  func aNoteThatMovesTwiceWhileAChangeSettlesItIsNamedByWhatItsRowHolds() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let arriving = try await noted(model, "arrives sealed")
    let key = try NotesCrypto.makeLockedNoteKey(password: "pw")
    let sealed = try NotesCrypto.sealLockedNote("arrives sealed", key: key)
    let moved = try NotesCrypto.sealLockedNote("moved elsewhere", key: key)
    await line.beforeNextKeyringPut {
      _ = try await otherStore().sealPlainNote(id: arriving, now: 1) { _ in sealed }
    }
    try await exec(
      """
      CREATE TRIGGER move_meanwhile BEFORE UPDATE ON notes WHEN OLD.id = '\(arriving)' AND OLD.text IS NULL BEGIN
        UPDATE notes SET blob = X'\(moved.bytes.map { paddedHex(Int($0), 2) }.joined())' WHERE id = OLD.id;
        SELECT RAISE(IGNORE);
      END
      """)
    let log = SystemLog(of: "store")

    #expect(await change(model, current: "pw", new: "pw2"))
    #expect(try await stored(arriving)?.blob == moved)
    #expect(
      model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [1])),
      "the note is left and not named")
    _ = try await log.lines(with: "the note's name") {
      $0.contains("a change left the locked note \(arriving)")
    }
    try await exec("DROP TRIGGER move_meanwhile")
  }

  @Test
  func aQuitWaitsForAPasswordChangeThatTheServerMayHaveTaken() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }

    let quit = QuitWait(
      try #require(
        model.finishWritingBeforeQuit(), "the quit goes on over a change that is not written"),
      of: model)
    await line.releaseHeldPut()
    try await waitUntil("the quit's end") { quit.actsLeftAtItsEnd != nil }
    let blob = try #require(try await stored(id)?.blob)
    #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret")
    await attempt.value
  }

  @Test
  func aQuitThatGivesUpOnAPasswordChangeSaysSoInTheLog() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let other = try await noted(model, "typed on during the change")
    // The sync of what was written before comes first: it is no part of what the quit waits for
    await time.pass(Waits.standard.syncDelay)
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    let log = SystemLog(of: "store")
    // By this note the line is told from another test's
    let release = holdTheActs(of: model)
    try type("typed on during the change!", into: other, of: model)

    let quit = QuitWait(try #require(model.finishWritingBeforeQuit()), of: model)
    await time.pass(Waits.standard.quit)
    try await waitUntil("the quit's bound") { quit.actsLeftAtItsEnd != nil }
    _ = try await log.lines(with: "the quit's line") {
      $0.contains("typing was not written: \(other)")
        && $0.contains("a password change was still moving the locked notes: true")
        && $0.contains("had sent nothing yet: false")
    }
    release()
    await line.releaseHeldPut()
    await attempt.value
  }

  /// A change whose commit the store refused, kept for the next sync.
  private func keptCommit(_ model: AppModel) async throws {
    try await refuseWrites()
    await change(model, current: "pw", new: "pw2")
    guard model.hasPendingCommit else { throw DidNot("the refused commit was not kept") }
    try await allowWrites()
  }

  /// The note typed into since the change is the settle's, whose derivations are no act.
  @Test
  func aQuitWaitsForTheNotesThatAKeptCommitLeavesToItsSettle() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    try await keptCommit(model)
    try await edit("secret, typed on", into: id, of: model)
    await derivations.close()
    let sync = Task { await model.syncNow() }
    try await waitUntil("the settle's derivation") { await derivations.heldCount == 1 }
    try await waitUntil("the end of the commit's act") { model.actsLeft == 0 }

    let quit = try #require(model.finishWritingBeforeQuit(), "a quit found nothing to wait for")
    await derivations.open()
    await quit.value
    let blob = try #require(try await stored(id)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret, typed on",
      "the app quit over a note on the old password")
    await sync.value
  }

  /// The quit is asked for between the commit's act and the settle, where neither an act nor a derivation is at work: the
  /// list has been read, and the model asks for the wait of the next sync.
  @Test
  func aQuitAskedForBetweenAKeptCommitAndItsSettleWaitsForTheSettle() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    try await keptCommit(model)
    try await edit("secret, typed on", into: id, of: model)
    await derivations.close()
    var actsLeftAsAsked: Int?
    var asked: QuitWait?
    time.asTheNextWaitIsAskedFor = {
      actsLeftAsAsked = model.actsLeft
      asked = model.finishWritingBeforeQuit().map { QuitWait($0, of: model) }
    }
    let sync = Task { await model.syncNow() }
    try await waitUntil("the settle's derivation") { await derivations.heldCount == 1 }
    try #require(actsLeftAsAsked == 0, "the quit was not asked for between the act and the settle")
    let quit = try #require(asked, "the app quit between the commit and its settle")
    #expect(quit.actsLeftAtItsEnd == nil, "the app quit as the settle derived")

    await derivations.open()
    try await waitUntil("the quit's end") { quit.actsLeftAtItsEnd != nil }
    let blob = try #require(try await stored(id)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret, typed on",
      "the app quit over a note on the old password")
    await sync.value
  }

  @Test
  func aKeyTypedAsAKeptCommitLandsStaysInItsNoteUnderTheNewPassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    try await keptCommit(model)
    let release = holdTheActs(of: model)
    let sync = Task { await model.syncNow() }
    try await waitUntil("the commit's turn asked for") { model.actsLeft == 2 }
    try type("secret, typed on", into: id, of: model)
    release()

    await sync.value
    await model.settled()
    #expect(model.detail == .copy(text: "secret, typed on"))
    #expect(model.notes.count == 1)
    let blob = try #require(try await stored(id)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret, typed on")
  }

  /// One key is written before the commit, which finds the row moved; one is typed while the settle derives its key, and
  /// one as its write waits for its turn. Where the store refuses the settle's write, the note is named by what its row
  /// holds after them.
  @Test(arguments: [false, true])
  func keysTypedWhileAChangeSettlesTheirNoteStayInItAndItIsMovedOrNamed(isRefused: Bool)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched(now: Self.clockThatNeverStands())
    let id = try await openLocked(model, "secret")
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    try await edit("secret 1", into: id, of: model)
    if isRefused {
      try await exec(
        "CREATE TRIGGER refuse_rewrap BEFORE UPDATE OF blob ON notes WHEN NEW.edited_at = OLD.edited_at "
          + "BEGIN SELECT RAISE(ABORT, 'refused'); END")
    }
    let releaseTheWriter = try await holdTheWriter()
    await line.releaseHeldPut()
    try await waitUntil("the commit's turn") { model.actsLeft == 1 }
    let release = holdTheActs(of: model)
    try type("secret 2", into: id, of: model)
    releaseTheWriter()
    try await waitUntil("the settle's turn asked for") { model.actsLeft == 3 }
    try type("secret 3", into: id, of: model)
    release()
    #expect(await attempt.value)
    await model.settled()

    #expect(model.detail == .copy(text: "secret 3"))
    #expect(try await storedRows().count == 1)
    let row = try #require(try await stored(id))
    let blob = try #require(row.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(blob, password: isRefused ? "pw" : "pw2").text == "secret 3")
    #expect(
      model.attentionLine
        == (isRefused ? .leftNotes(LeftNotes(ofAKnownForm: [row.updatedAt])) : nil),
      "the note is on the old password and nothing says so")
    guard isRefused else { return }
    try await edit("secret 4", into: id, of: model)
    let typedOn = try #require(try await stored(id))
    #expect(
      model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [typedOn.updatedAt])),
      "a key under the old password ended the sentence")
  }

  @Test
  func anUndoOfALockedNoteDeletedBeforeAChangeMovedTheNotesNamesIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let row = try #require(try await stored(id))
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    await delete(row, of: model)
    await line.releaseHeldPut()
    #expect(await attempt.value)

    model.undoDelete()
    await model.settled()
    #expect(try await stored(id)?.blob == row.blob)
    try await waitUntil("the note's name") {
      model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [row.updatedAt]))
    }
  }

  /// The record refused the session's password since a change moved the notes, so nothing tells of a locked note that is
  /// back whether the change left it. Of a plain one there is nothing to tell.
  @Test(arguments: [false, true])
  func aNoteThatIsBackWithNoPasswordInTheSessionHasItsLineInTheLogWhereItIsLocked(isLocked: Bool)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    let plain = try await noted(model, "plain")
    let masterKey = try #require(try await keychain.masterKey())
    try await api.replaceKeyring(
      with: NotesCrypto.makeKeyring(masterKey: masterKey, password: "theirs 12"))
    model.pressLock()
    try await waitUntil("the press's end") { model.lockSheet?.failure == .changedElsewhere }
    model.lockSheetDismissed()
    await model.settled()
    try #require(!model.hasVerifiedPassword)

    let id = isLocked ? left.id : plain
    await delete(try #require(model.notes.first { $0.id == id }), of: model)
    let log = SystemLog(of: "store")
    model.undoDelete()
    await model.settled()
    try await waitUntil("the end of a look at the note") { model.besideTheActsLeft == 0 }
    try #require(try await stored(id) != nil)
    let lines = try await log.linesSoFar().filter { $0.contains("left note \(id): ") }
    #expect(
      lines
        == (isLocked
          ? [
            "the session holds no password that would tell whether a change left note \(id): it was not there as the change moved the notes"
          ] : []))
  }

  /// The key is gone right after the Undo of a locked note that a change did not find.
  ///
  /// - Once the change has ended: the look at the note is held at its derivation, and the session stands until it is done. An
  ///   end that does not wait for the look leaves the screen in the turn that it begins in.
  /// - As the change still has its last read to do: the end of the session and the look both wait for the change, and the
  ///   note is named all the same. An end that does not wait for the look fails here only where it goes on before the look
  ///   has taken the session's password, which nothing here decides.
  @Test(arguments: [false, true])
  func aLockedNoteBroughtBackAsTheKeyGoesIsNamedInTheNextSession(asTheChangeEnds: Bool)
    async throws
  {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    let row = try #require(try await stored(id))
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    await delete(row, of: model)
    try #require(model.selectedNoteID == nil)
    if asTheChangeEnds { await listReads.close() }
    await line.releaseHeldPut()
    if asTheChangeEnds {
      try await waitUntil("the read behind the commit") { await listReads.heldCount == 1 }
      await listReads.letTheHeldGoOn()
      try await waitUntil("the read behind the settle") { await listReads.heldCount == 1 }
      await listReads.letTheNextOnesPass()
    } else {
      #expect(await attempt.value)
    }

    if !asTheChangeEnds { await derivations.close() }
    model.undoDelete()
    try await waitUntil("the end of the Undo's act") { model.actsLeft == 0 }
    if !asTheChangeEnds {
      try await waitUntil("the look's derivation") { await derivations.heldCount == 1 }
    }
    try #require(model.besideTheActsLeft == 1, "the look at the note has ended")
    keychain.delete()
    var isEnding = false
    let editor = Composing { isEnding = true }
    model.editor = editor
    let sync = Task { await model.syncNow() }
    try await waitUntil("the session's end begun") { isEnding }
    #expect(screen(model) == "ready", "the session ended before the look at the note")
    await derivations.open()
    await listReads.open()
    #expect(await attempt.value)
    await sync.value
    withExtendedLifetime(editor) {}
    try #require(screen(model) == "unlock", "the session did not end")
    try await waitUntil("the end of the look at the note") { model.besideTheActsLeft == 0 }

    await model.unlock(with: "pw2")
    try #require(screen(model) == "ready")
    try #require(try await stored(id)?.blob == row.blob)
    #expect(model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [row.updatedAt])))
  }

  /// The key typed before the commit leaves the settle a note, whose write has its turn after the Undo's.
  @Test
  func anUndoOfALockedNoteWhileAChangeSettlesTheNotesMovesItToo() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let deleted = try await noted(model, "deleted")
    try await locked(model, id: deleted)
    let row = try #require(try await stored(deleted))
    let open = try await openLocked(model, "secret")
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    await delete(row, of: model)
    try await edit("secret, typed on", into: open, of: model)
    let releaseTheWriter = try await holdTheWriter()
    await line.releaseHeldPut()
    try await waitUntil("the commit's turn") { model.actsLeft == 1 }
    model.undoDelete()
    releaseTheWriter()
    #expect(await attempt.value)
    await model.settled()

    for (id, text) in [(deleted, "deleted"), (open, "secret, typed on")] {
      let blob = try #require(try await stored(id)?.blob)
      #expect(try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == text)
    }
    #expect(model.attentionLine == nil)
  }

  @Test
  func aLockedNoteDeletedWhileAChangeSettlesItAndBroughtBackAfterIsNamed() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    try await edit("secret, typed on", into: id, of: model)
    let row = try #require(try await stored(id))
    let releaseTheWriter = try await holdTheWriter()
    await line.releaseHeldPut()
    try await waitUntil("the commit's turn") { model.actsLeft == 1 }
    var isCommitted = false
    let release = holdTheActs(of: model) { isCommitted = true }
    model.pressDelete(row)
    releaseTheWriter()
    try await waitUntil("the settle's turn behind the delete's") {
      isCommitted && model.actsLeft == 3
    }
    release()
    #expect(await attempt.value)
    #expect(model.attentionLine == .undoOffer)

    model.undoDelete()
    await model.settled()
    #expect(try await stored(id)?.blob == row.blob)
    try await waitUntil("the note's name") {
      model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [row.updatedAt]))
    }
  }

  @Test
  func aLeftNoteTypedIntoOverAnotherDevicesBlobIsNamedAndTheirCopyIsNot() async throws {
    defer { keychain.delete() }
    let model = try await launched(now: Self.clockThatNeverStands())
    let id = try await openLocked(model, "secret")
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    try await edit("secret 1", into: id, of: model)
    try await exec(
      "CREATE TRIGGER refuse_rewrap BEFORE UPDATE OF blob ON notes WHEN NEW.edited_at = OLD.edited_at "
        + "BEGIN SELECT RAISE(ABORT, 'refused'); END")
    await line.releaseHeldPut()
    #expect(await attempt.value)
    try await exec("DROP TRIGGER refuse_rewrap")
    let left = try #require(try await stored(id))
    try #require(model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [left.updatedAt])))
    let theirs = try NotesCrypto.sealLockedNote(
      "from elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    _ = try await otherStore().rewrapLockedBlobs([
      BlobChange(id: id, expected: try #require(left.blob), blob: theirs)
    ])

    try await edit("secret 2", into: id, of: model)
    let typedOn = try #require(try await stored(id))
    #expect(try await sealedText(id) == "secret 2")
    #expect(try await storedRows().count == 2)
    #expect(model.attentionLine == .leftNotes(LeftNotes(ofAKnownForm: [typedOn.updatedAt])))
  }

  @Test
  func anUndoPressedTwiceBringsTheNoteBackOnceThoughAnotherTextIsInItBetween() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "typed")
    await delete(try #require(model.selectedNote), of: model)
    let release = holdTheActs(of: model)
    model.undoDelete()
    model.editTyped(id: id, in: .plain, from: "typed", to: "typed on")
    model.undoDelete()
    release()
    await model.settled()
    #expect(try await storedRows().map(\.text) == ["typed on"])
  }

  @Test
  func anUndoWhoseOfferEndsBeforeItsTurnBringsTheNoteBack() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "typed")
    await model.syncNow()
    await delete(try #require(model.selectedNote), of: model)
    let release = holdTheActs(of: model)
    model.undoDelete()
    await time.pass(Waits.standard.undoOffer)
    release()
    await model.settled()
    #expect(try await stored(id)?.text == "typed")
  }

  /// The commit waits for the store's writer, and its key comes behind it.
  @Test
  func aKeyTypedWhileAChangeIsBeingWrittenStaysInItsNoteUnderTheNewPassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await openLocked(model, "secret")
    await line.holdNextKeyringPutAnswer()
    let attempt = Task { await change(model, current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    let release = try await holdTheWriter()
    await line.releaseHeldPut()
    try await waitUntil("the commit's turn") { model.actsLeft == 1 }
    try type("secret, typed on", into: id, of: model)
    release()

    #expect(await attempt.value)
    await model.settled()
    #expect(model.detail == .copy(text: "secret, typed on"))
    #expect(model.notes.count == 1)
    let blob = try #require(try await stored(id)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(blob, password: "pw2").text == "secret, typed on")
  }

  @Test
  func aDiscardedEmptyNoteIsPushedWithoutAFurtherKeystroke() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: id, text: "typed", now: 1)
    await model.syncNow()
    try #require(
      try await otherStore().writeEdit(
        id: id, .plain(""), typedOver: .text("typed"), bringsBack: false,
        now: millisecondsSince1970(), timeZone: .gmt
      ).isInPlace)
    await model.syncNow()
    model.select(id)
    await model.settled()

    model.select(nil)
    await model.settled()
    await time.pass(Waits.standard.syncDelay)
    #expect(await api.row(id)?.isDeleted == true, "no sync followed the discard")
  }

  @Test
  func aDiscardTheStoreRefusedSaysCouldNotDelete() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    await model.openNewNote()
    try await refuseWrites()

    model.select(nil)
    await model.settled()
    #expect(model.storeFailures.last == .discard, "a discard the store refused said nothing")
    #expect(model.attentionLine == .storeFailure(Message.couldNotDelete))
  }

  enum NothingLeftToDiscard: CaseIterable {
    case byADiscardThatLands
    case byTheDiscardOfAnotherEmptyNote
    case byADelete
    case byAKey
  }

  @Test(arguments: NothingLeftToDiscard.allCases)
  func aRefusedDiscardsSentenceStandsUntilADiscardLandsOrNothingIsLeftToDiscard(
    _ ended: NothingLeftToDiscard
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let other = try await noted(model, "other")
    await model.openNewNote()
    let empty = try #require(model.selectedNoteID)
    try await refuseWrites()
    model.select(other)
    await model.settled()
    try await allowWrites()
    model.select(nil)
    await model.settled()
    #expect(
      model.attentionLine == .storeFailure(.couldNotDelete),
      "a note with a text was left, and the empty one is there still")

    switch ended {
    case .byADiscardThatLands:
      model.select(empty)
      model.select(nil)
    case .byTheDiscardOfAnotherEmptyNote:
      model.select(other)
      await model.openNewNote()
      try #require(model.selectedNoteID != empty)
      model.select(nil)
    case .byADelete:
      model.pressDelete(try #require(model.notes.first { $0.id == empty }))
    case .byAKey:
      model.select(empty)
      await model.settled()
      try type("typed", into: empty, of: model)
    }
    await model.settled()
    #expect(model.storeFailures == [], "the sentence outlived what it is said of")
  }

  @Test
  func aRefusedDeletesSentenceAndARefusedDiscardsEachEndByTheirOwn() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "kept")
    await model.openNewNote()
    try await refuseWrites()
    await delete(try #require(model.notes.first { $0.id == id }), of: model)
    model.select(id)
    await model.settled()
    #expect(model.storeFailures == [.delete, .discard])

    try await allowWrites()
    await delete(try #require(model.notes.first { $0.id == id }), of: model)
    #expect(model.storeFailures == [.discard], "a delete that landed ended a discard's sentence")
  }

  @Test
  func aSecondLockPressDuringASheetsSealLeavesTheSheetWorking() async throws {
    defer { keychain.delete() }
    let id = try await noted(try await launched(), "secret")
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    await line.holdNextKeyringRead()
    model.pressLock()
    let submit = Task { await model.submitLockSheet(noteID: id, password: "pw") }
    try await waitUntil("the sheet's seal at its read") { await line.heldReadCount > 0 }

    model.pressLock()
    #expect(
      model.lockSheet == LockSheet(noteID: id, isWorking: true),
      "a second Lock press took the sheet's running seal for idle")
    await line.releaseHeldRead()
    await submit.value
    #expect(model.lockSheet == nil)
    #expect(try await stored(id)?.isLocked == true)
  }

  @Test
  func aSealTheStoreRefusedSaysCouldNotLock() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await refuseWrites()

    model.pressLock()
    try await waitUntil("the press's end") { model.lockPress?.isWorking != true }
    #expect(
      model.lockPress == LockPress(noteID: id, isWorking: false, failure: .couldNotLock),
      "a seal the store refused said nothing")
    #expect(try await stored(id)?.text == "secret")
  }

  @Test
  func aSealIsPushedWithoutAFurtherKeystroke() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: id, text: "secret", now: 1)
    await model.syncNow()
    let plain = try #require(await api.row(id)?.blob, "the note never reached the server")
    model.select(id)
    await model.settled()
    try await locked(model, id: id)

    await time.pass(Waits.standard.syncDelay)
    #expect(await api.row(id)?.blob != plain, "no sync followed the seal")
  }

  @Test
  func anEditIsPushedWithNoFurtherKeystroke() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "typed")

    await time.pass(Waits.standard.syncDelay - .milliseconds(1))
    #expect(await api.row(id) == nil, "the keystroke was pushed before the wait's end")
    await time.pass(.milliseconds(1))
    #expect(await api.row(id) != nil, "no sync followed the keystroke")
  }

  /// The wait each edit begins outlasts the test, which ends them itself: the first edit's comes after the last edit.
  @Test
  func anEditsSyncRestartsWithEachKeystroke() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "typed")
    let first = try #require(syncWait(of: model))
    try await edit("typed more", into: id, of: model)
    let last = try #require(syncWait(of: model))
    let asked = await line.changesReads

    await model.syncWaitEnded(first)
    #expect(
      await line.changesReads == asked,
      "the first keystroke's sync ran though a later keystroke came")
    #expect(await api.row(id) == nil)
    await model.syncWaitEnded(last)
    #expect(await api.row(id) != nil, "the last keystroke's sync did not run")
  }

  private func syncWait(of model: AppModel) -> UUID? {
    guard case .notes(let session) = model.route else { return nil }
    return session.syncWait
  }

  @Test
  func aNoteWithAnOpenCopyGetsNoLockedDetail() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))

    model.select(nil)
    await model.settled()
    model.select(id)
    await model.settled()
    #expect(model.isOpen(id), "leaving the note and selecting it again closed its copy")
    #expect(model.detail?.lockedLine == nil, "a note with an open copy got the locked detail")
  }

  @Test
  func anUnlockPressWithNoPasswordForTheSessionSaysNothing() async throws {
    defer { keychain.delete() }
    let first = try await launched()
    let id = try await noted(first, "secret")
    try await locked(first, id: id)
    let model = try await relaunched()
    model.select(id)
    await model.settled()
    try #require(model.detail == .prompt(LockedLine()), "the new session kept the last one's seal")

    await model.openLockedNote(id: id)
    #expect(
      model.detail == .prompt(LockedLine()), "an Unlock press with no password ended as a failure")
  }

  @Test
  func anUnlockPressForANoteThatIsNotSelectedOpensNothing() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)

    await model.openLockedNote(id: left.id, password: "another password 12")
    #expect(!model.isOpen(left.id), "an Unlock press opened a note that is not selected")
  }

  @Test
  func anOpenThatBeginsTakesTheLastAttemptsSentenceAway() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.openLockedNote(id: id, password: "typo")
    #expect(model.detail?.lockedLine?.failure == .wrongPassword)
    try #require(model.detail?.lockedLine?.failure == .wrongPassword, "the typo left no sentence")

    await derivations.close()
    let open = Task { await model.openLockedNote(id: id, password: "pw") }
    try await waitUntil("the open working") { model.detail?.lockedLine?.isWorking == true }
    #expect(
      model.detail?.lockedLine?.failure == nil,
      "the last attempt's sentence stands while the open works")
    await derivations.open()
    await open.value
    #expect(model.isOpen(id))
  }

  @Test
  func anUnlockPressOnANoteWhoseRowIsGoneSaysNothing() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    try await deleteInTheStore(id)

    await model.openLockedNote(id: id)
    #expect(
      model.detail == .lockedLook(LockedLine()), "a note whose row is gone was said not unlocked")
    #expect(!model.isOpen(id))
  }

  @Test(arguments: LaterForm.allCases)
  func aBlobThisBuildCannotReadIsSaidUnreadableUnderTheSessionsPasswordAndCanBeDeleted(
    form: LaterForm
  ) async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "from a newer build")
    _ = try await rowLockedByALaterBuild(id, text: "from a newer build", form: form)
    model.select(nil)
    await model.settled()
    // The list is read again, and shows the row locked
    await model.syncNow()
    model.select(id)
    await model.settled()

    try await waitUntil("the open's failure") { model.detail?.lockedLine?.failure != nil }
    #expect(
      model.detail?.lockedLine?.failure == Message.unlockNoteUnreadable,
      "a blob this build cannot read was taken for a wrong password")
    #expect(!model.isOpen(id))

    // This session showed the text, and nothing says that the blob holds it: the first press is told so
    await delete(try #require(model.notes.first { $0.id == id }), of: model)
    #expect(model.attentionLine == .changedBeforeDelete)
    await delete(try #require(model.notes.first { $0.id == id }), of: model)
    #expect(!model.notes.contains { $0.id == id })
    #expect(try await stored(id) == nil)
    #expect(model.attentionLine == .undoOffer)
  }

  @Test
  func aRefusedDeleteSentenceEndsWithTheNextDeleteThatLands() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let one = try await noted(model, "one")
    let two = try await noted(model, "two")
    try await refuseWrites()
    await delete(try #require(model.notes.first { $0.id == one }), of: model)
    try #require(model.storeFailures.last == .delete, "the delete was not refused")

    try await allowWrites()
    await delete(try #require(model.notes.first { $0.id == two }), of: model)
    #expect(
      model.storeFailures.isEmpty, "a delete that landed left the refused one's sentence standing")
    #expect(model.attentionLine == .undoOffer)
  }

  @Test
  func aDeleteIsPushedWithoutAFurtherKeystroke() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: id, text: "secret", now: 1)
    await model.syncNow()
    try #require(await api.row(id) != nil, "the note never reached the server")

    await delete(try #require(model.notes.first), of: model)
    await time.pass(Waits.standard.syncDelay)
    #expect(await api.row(id)?.isDeleted == true, "no sync followed the delete")
  }

  @Test
  func anUndoIsPushedWithoutAFurtherKeystroke() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: id, text: "secret", now: 1)
    await model.syncNow()
    await delete(try #require(model.notes.first), of: model)
    await time.pass(Waits.standard.syncDelay)
    try #require(await api.row(id)?.isDeleted == true, "no sync followed the delete")

    model.undoDelete()
    await model.settled()
    await time.pass(Waits.standard.syncDelay)
    #expect(await api.row(id)?.isDeleted == false, "no sync followed the undo")
  }

  @Test
  func aNewOffersWaitStartsAtItsOwnDeleteAndTheFirstsTimerLeavesIt() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "one")
    await delete(try #require(model.selectedNote), of: model)
    await time.pass(Waits.standard.undoOffer / 2)
    _ = try await noted(model, "two")
    await delete(try #require(model.selectedNote), of: model)

    await time.pass(Waits.standard.undoOffer - .milliseconds(1))
    #expect(
      model.undoOffer != nil,
      "the first delete's timer ended the second offer, or none was made")
    await time.pass(.milliseconds(1))
    #expect(model.undoOffer == nil, "the second offer stands past its time")
  }

  @Test
  func anEndedSessionsUndoTimerEndsNoOfferOfTheNextOne() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    _ = try await noted(model, "one")
    await delete(try #require(model.selectedNote), of: model)
    try await endSession(of: model, unlockedBy: "another password 12")
    _ = try await noted(model, "two")
    await time.pass(Waits.standard.undoOffer / 2)
    await delete(try #require(model.selectedNote), of: model)

    await time.pass(Waits.standard.undoOffer - .milliseconds(1))
    #expect(
      model.undoOffer != nil,
      "the ended session's timer ended the new session's offer, or none was made")
    await time.pass(.milliseconds(1))
    #expect(model.undoOffer == nil, "the new session's offer stands past its time")
  }

  @Test
  func becomingActiveOnTheNotesSyncs() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: id, text: "typed meanwhile", now: 1)

    await model.appBecameActive()
    try await waitUntil("the sync that becoming active started") { await api.row(id) != nil }
  }

  @Test
  func becomingActiveWithNoConnectionRechecksTheServer() async throws {
    defer { keychain.delete() }
    await line.set(.keyringReadsFail)
    let model = try await openModel(keychain: keychain)
    await model.start()
    try #require(screen(model) == "noConnection")
    await line.set(.none)

    await model.appBecameActive()
    try await waitUntil("the recheck") { screen(model) == "setup" }
  }

  @Test
  func aCopyWhoseRowCannotBeReadIsClosedByTheSync() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))
    try await exec("DROP TABLE notes")

    await model.syncNow()
    await model.settled()
    #expect(!model.isOpen(id), "a copy whose row cannot be read stayed open")
  }

  @Test
  func aLeftNoteTheSelectionOpensSaysItWasLockedWithAnotherPassword() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    model.select(nil)
    await model.settled()
    model.select(left.id)
    await model.settled()

    try await waitUntil("the open's refusal") { model.detail?.lockedLine?.failure != nil }
    #expect(
      model.detail?.lockedLine?.failure == Message.lockedWithAnotherPassword,
      "the open with the session's password ended on \(model.detail?.lockedLine?.failure?.text ?? "no sentence")"
    )
    #expect(
      model.detail?.isPrompt == true, "the detail did not ask for the password it was locked with")
  }

  @Test(arguments: [
    (Message.noConnection, "Notes can't reach the server. Connect to your tailnet and try again."),
    (Message.noConnectionScreen, "Connect to your tailnet. Notes will keep trying."),
    (Message.otherForm, "The server and this app are of different versions."),
    (Message.wrongPassword, "That password is incorrect. Try again."),
    (Message.couldNotSetUp, "Notes couldn't set your password. Try again."),
    (Message.couldNotChangePassword, "Notes couldn't change the password. Try again."),
    (Message.couldNotLock, "Notes couldn't lock the note. Try again."),
    (
      Message.lockedElsewhereFirst,
      "Another device locked this note first. What you typed here is in a conflicted copy that isn't locked. To lock it, open the copy and press Lock."
    ),
    (Message.couldNotUnlock, "Notes couldn't unlock the note. Try again."),
    (
      Message.noConnectionToLock,
      "Notes can't reach the server to lock this note. Connect to your tailnet and try again."
    ),
    (
      Message.keyringUnusable,
      "The server's password record is damaged. Notes can't sync, lock, unlock or change a password until it is repaired."
    ),
    (
      Message.changedElsewhere,
      "Your password was changed on another device. Enter that password to continue."
    ),
    (
      Message.lockedWithAnotherPassword,
      "This note wasn't locked with your current password. Enter the password it was locked with."
    ),
    (
      Message.changeNotFinished,
      "Notes changed the password on the server, but couldn't update the locked notes on this device. They still open with your old password. Notes will keep trying."
    ),
    (
      Message.unlockKeychainUnreadable,
      "Notes can't read its key in the Keychain. Unlock the device. Notes will try again."
    ),
    (
      Message.unlockNoteUnreadable,
      "This note was locked by a newer version of Notes. Update Notes on this device to open it."
    ),
    (Message.unlockFirstDevicePrompt, "Enter the password you created on your other device."),
    (Message.unlockPasswordPrompt, "Enter your password."),
    (Message.couldNotEdit, "Notes couldn't save this change. Your next change saves the note."),
    (Message.couldNotCreate, "Notes couldn't create a note. Try again."),
    (Message.couldNotDelete, "Notes couldn't delete the note. Try again."),
    (
      Message.changedBeforeDelete,
      "This note was changed on another device. To delete it anyway, delete it again."
    ),
    (Message.couldNotUndo, "Notes couldn't undo the delete. Try again."),
    (Message.couldNotRead, "Notes couldn't load your notes. Notes will try again."),
    (Message.cantReachServer, "Can't Reach the Server"),
    (Message.cantUseServer, "Can't Use the Server"),
    (Message.cantOpenNotes, "Can't Open Notes"),
    (
      Message.cantOpenNotesDetail,
      "Notes can't open its notes on this device. Restart the device, then try again. Notes that finished syncing are safe on the server."
    ),
    (Message.tryAgain, "Try Again"),
    (Message.lockedNote, "Locked Note"),
    (Message.lockedConflictedCopy, "Locked Conflicted Copy"),
    (
      Message.changePasswordNeedsSetup, "Notes has no password yet. Create one in the Notes window."
    ),
    (Message.changePasswordNeedsUnlock, "Unlock Notes in its window to change the password."),
    (
      Message.changePasswordNeedsConnection,
      "Notes can't reach the server. Connect to your tailnet to change the password."
    ),
    (
      Message.serverWithoutTheNotes,
      "This server doesn't have your notes. Check that it opened the right database. The notes on this device are safe, and Notes will keep trying."
    ),
    (Message.useThisServer, "Use This Server…"),
    (Message.useThisServerTitle, "Use This Server?"),
    (
      OtherServer.noKeyring.whatUsingItDoes,
      "You'll create a new password, and the notes on this device will be sent to this server. Notes that are only on your other server won't be."
    ),
    (
      OtherServer.anotherKeyring.whatUsingItDoes,
      "You'll enter this server's password, and the notes on this device will be added to the notes there. Notes that are only on your other server won't be."
    ),
    (Message.serversPasswordPrompt, "Enter this server's password."),
    (Message.couldNotUseThisServer, "Notes couldn't use this server. Try again."),
    (Message.passwordChanged, "Notes changed the password."),
    (
      Message.changeDidNotFinish(because: .couldNotChangePassword),
      "Notes couldn't change the password. Try again."
    ),
    (
      Message.changeDidNotFinish(because: .wrongPassword),
      "The password change didn't finish. That password is incorrect. Try again."
    ),
    (
      Message.changeDidNotFinish(because: .serverWithoutTheNotes),
      "The password change didn't finish."
    ),
  ])
  func theScreensSentencesAreByteExact(message: Message, sentence: String) {
    #expect(message.text == sentence)
  }

  @Test
  func aChangePressedWhileAKeptCommitLandsWaitsForTheLandingAndMovesEveryNote() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: id, text: "secret", now: 1)
    let sealedUnderOld = try NotesCrypto.sealLockedNote(
      "secret", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(
      try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealedUnderOld }.isSealed)
    var arriving: [String] = []
    for _ in 1...5 {
      let row = UUID().uuidString.lowercased()
      try await otherStore().createNote(id: row, text: "arrives", now: 1)
      arriving.append(row)
    }
    await model.syncNow()
    let arrivals = arriving
    await line.beforeNextKeyringPut {
      for row in arrivals {
        let sealed = try NotesCrypto.sealLockedNote(
          "arrives", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
        _ = try await otherStore().sealPlainNote(id: row, now: 1) { _ in sealed }
      }
    }
    try await exec(
      "CREATE TRIGGER refuse_commit BEFORE UPDATE ON notes WHEN OLD.id = '\(id)' "
        + "BEGIN SELECT RAISE(ABORT, 'refused'); END")
    await change(model, current: "pw", new: "pw2")
    try #require(model.hasPendingCommit)
    try await exec("DROP TRIGGER refuse_commit")

    let landing = Task { await model.syncNow() }
    try await waitUntil("the kept commit's write") {
      await (try? stored(id)?.blob) != sealedUnderOld
    }
    #expect(await change(model, current: "pw2", new: "pw3"))
    await landing.value
    for row in [id] + arriving {
      let blob = try #require(try await stored(row)?.blob)
      #expect(
        (try? NotesCrypto.unlockLockedNote(blob, password: "pw3")) != nil,
        "a note the landing moved was left behind by the change pressed meanwhile")
    }
    #expect(model.attentionLine == nil)
  }

  @Test
  func aFinishedChangeUploadsTheNotesItMovedWithNoFurtherTrigger() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: id, text: "secret", now: 1)
    let sealed = try NotesCrypto.sealLockedNote(
      "secret", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    try #require(try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealed }.isSealed)
    let arriving = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: arriving, text: "arrives sealed", now: 1)
    await model.syncNow()
    try #require(try await uploadedLock(id) == sealed, "the locked note never reached the server")
    let arrivingSealed = try NotesCrypto.sealLockedNote(
      "arrives sealed", key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    await line.beforeNextKeyringPut {
      _ = try await otherStore().sealPlainNote(id: arriving, now: 1) { _ in arrivingSealed }
    }

    #expect(await change(model, current: "pw", new: "pw2"))
    let moved = try #require(try await stored(id)?.blob)
    let settled = try #require(try await stored(arriving)?.blob)
    #expect(
      try NotesCrypto.unlockLockedNote(settled, password: "pw2").text
        == "arrives sealed")
    await time.pass(Waits.standard.syncDelay)
    #expect(try await uploadedLock(id) == moved, "no sync followed the change")
    #expect(try await uploadedLock(arriving) == settled)
  }

  @Test
  func anUndoneDeleteOfANoteOpenInTheSessionShowsItLocked() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = try await noted(model, "secret")
    try await locked(model, id: id)
    await model.openLockedNote(id: id)
    #expect(model.isOpen(id))

    await delete(try #require(model.selectedNote), of: model)
    model.undoDelete()
    await model.settled()
    #expect(model.selectedNoteID == id)
    #expect(!model.isOpen(id), "the delete left the note's copy open")
    #expect(model.detail == .lockedLook(LockedLine()))
  }

  @Test
  func aLaunchWhoseKeychainAndRecordReadsFailKeepsItsPromptAndSentenceWhenARecheckReachesTheServer()
    async throws
  {
    defer { keychain.delete() }
    _ = try await launched()
    var refusingCopy = SecItemCalls.system
    refusingCopy.copy = { _, _ in errSecInteractionNotAllowed }
    let failing = MasterKeychain(service: keychain.service, calls: refusingCopy)
    await line.set(.keyringReadsFail)
    let model = try await openModel(keychain: failing)
    await model.start()
    try #require(screen(model) == "noConnection")

    await line.set(.none)
    await time.pass(Waits.standard.recheck)
    #expect(screen(model) == "unlock", "the recheck did not reach the server")
    #expect(unlockPrompt(model) == .unlockPasswordPrompt)
    #expect(formFailure(model) == .unlockKeychainUnreadable)
  }

  @Test
  func aDeleteOfARowAlreadyDeletedHereSaysNothingAndOffersNoUndo() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let id = UUID().uuidString.lowercased()
    try await otherStore().createNote(id: id, text: "uploaded", now: 1)
    await model.syncNow()
    try #require(await api.row(id) != nil, "the note never reached the server")
    let listed = try #require(model.notes.first { $0.id == id })
    try await deleteInTheStore(id)
    try #require(try await tombstoneCount(id) == 1)

    await delete(listed, of: model)
    #expect(model.undoOffer == nil, "a delete of a row already deleted offered an undo")
    #expect(model.storeFailures.isEmpty)
    #expect(model.notes.isEmpty)
  }

  @Test
  func aLeftNoteThatAPullRewrapsWithItsDateKeptIsNoLongerNamed() async throws {
    defer { keychain.delete() }
    let model = try await launched()
    let left = try await leftByAChange(model)
    await model.syncNow()
    let rewrapped = try NotesCrypto.sealLockedNote(
      "sealed elsewhere", key: NotesCrypto.makeLockedNoteKey(password: "pw2"))
    try await api.saveElsewhere(left.id, lock: rewrapped, updatedAt: left.updatedAt)

    await model.syncNow()
    #expect(try await stored(left.id)?.blob == rewrapped, "the pull did not take the rewrap")
    #expect(try await stored(left.id)?.updatedAt == left.updatedAt)
    #expect(
      model.attentionLine == nil,
      "the sentence names a note another device moved to the new password")
  }

  enum LockedNoteKeyring {
    case unreachable
    case sayingNothing
    case damaged
  }

  enum LaterForm: CaseIterable {
    /// The format byte of today's form, over fewer bytes than its header has.
    case shorterThanTheHeader
    case unknownFormatByte
  }

  private func rowLockedByALaterBuild(_ id: String, text: String, form: LaterForm) async throws
    -> LockedNote
  {
    let sealed = try NotesCrypto.sealLockedNote(
      text, key: NotesCrypto.makeLockedNoteKey(password: "pw"))
    let sealedByStore = try await otherStore().sealPlainNote(id: id, now: 1) { _ in sealed }
    guard sealedByStore.isSealed else { throw DidNot("the store did not seal the row") }
    let unreadable =
      switch form {
      case .shorterThanTheHeader: LockedNote(bytes: sealed.bytes.prefix(60))
      case .unknownFormatByte: LockedNote(bytes: Data([0x05]) + sealed.bytes.dropFirst())
      }
    try await exec(
      "UPDATE notes SET blob = X'\(unreadable.bytes.map { paddedHex(Int($0), 2) }.joined())' WHERE id = '\(id)'"
    )
    return unreadable
  }

  private func changeSealingMeanwhile(_ model: AppModel) async throws -> Bool {
    await line.holdNextKeyringPut()
    model.openChangeForm()
    let attempt = Task { await model.changePassword(current: "pw", new: "pw2") }
    try await waitUntil("the change at its PUT") { await line.heldPutCount > 0 }
    model.pressLock()
    try await waitUntil("the seal meanwhile") {
      model.selectedNote?.isLocked == true && model.lockPress == nil
    }
    await line.releaseHeldPut()
    await attempt.value
    return model.changeForm?.isShown == false
  }

  private func endSession(of model: AppModel, unlockedBy password: Password) async throws {
    try await api.replaceKeyring(
      with: NotesCrypto.makeKeyring(masterKey: NotesCrypto.makeMasterKey(), password: password))
    keychain.delete()
    await model.syncNow()
    try await waitUntil("the unlock screen") { screen(model) == "unlock" }
    await model.unlock(with: password)
    guard screen(model) == "ready" else {
      throw DidNot("the unlock with the new password ended on \(screen(model))")
    }
  }
}

extension Detail {
  fileprivate var isPrompt: Bool {
    guard case .prompt = self else { return false }
    return true
  }
}

private actor Line: NotesAPI {
  enum Fault: Equatable {
    case none
    case keyringReadsFail
    case keyringPutNeverArrives
    case keyringPutAnswerIsLost
    case keyringReadsAnswer500
    /// No read of the keyring and no put gets through, nor the answer to a put that is on its way.
    case connectionIsLost
    /// The server has none of the paths this app asks.
    case everyPathAnswers404
    /// The server is started again, on the database it had, between each read of the keyring and the put behind it.
    case startsBeforeEachKeyringPut
    /// The connection breaks once the server took the put, and the system sends the request again by itself: the app hears
    /// the answer to the second alone.
    case keyringPutIsHeardTwice(startsBetween: Bool)
  }

  private let server: FakeServerAPI
  private var fault = Fault.none
  private var beforeKeyringPut: (@Sendable () async throws -> Void)?
  private var beforeRead: (left: Int, act: @Sendable () async throws -> Void)?
  private var readsHeld = false
  private var heldReads = 0
  private var readGoesOn: CheckedContinuation<Void, Never>?
  private var changesAsked = 0
  private var changesLetThrough: Int?
  private var heldChanges = 0
  private var changesGoOn: CheckedContinuation<Void, Never>?
  private var keyringsAsked = 0
  private var keyringPutsAsked = 0
  private var putsHeld = false
  private var putAnswersHeld = false
  private var heldPuts = 0
  private var putGoesOn: CheckedContinuation<Void, Never>?

  init(to server: FakeServerAPI) {
    self.server = server
  }

  func set(_ fault: Fault) {
    self.fault = fault
  }

  func beforeNextKeyringPut(_ act: @escaping @Sendable () async throws -> Void) {
    beforeKeyringPut = act
  }

  func holdNextKeyringRead() {
    readsHeld = true
  }

  var heldReadCount: Int {
    heldReads
  }

  func releaseHeldRead() {
    readsHeld = false
    readGoesOn?.resume()
    readGoesOn = nil
  }

  /// `act` runs before the server hears the keyring read that comes once `count` more were asked.
  func beforeKeyringRead(after count: Int, _ act: @escaping @Sendable () async throws -> Void) {
    beforeRead = (count, act)
  }

  func holdNextKeyringPut() {
    putsHeld = true
  }

  func holdNextKeyringPutAnswer() {
    putAnswersHeld = true
  }

  var heldPutCount: Int {
    heldPuts
  }

  func releaseHeldPut() {
    putsHeld = false
    putAnswersHeld = false
    putGoesOn?.resume()
    putGoesOn = nil
  }

  var changesReads: Int {
    changesAsked
  }

  var keyringReads: Int {
    keyringsAsked
  }

  var keyringPuts: Int {
    keyringPutsAsked
  }

  /// Holds the read of the changes that comes once `count` more were answered.
  func holdChangesRead(after count: Int) {
    changesLetThrough = count
  }

  var heldChangesCount: Int {
    heldChanges
  }

  func releaseHeldChanges() {
    changesLetThrough = nil
    changesGoOn?.resume()
    changesGoOn = nil
  }

  func changes(since: Int) async throws -> ChangesResponse {
    changesAsked += 1
    if let left = changesLetThrough {
      changesLetThrough = left > 0 ? left - 1 : nil
      if left == 0 {
        heldChanges += 1
        await withCheckedContinuation { changesGoOn = $0 }
      }
    }
    if fault == .everyPathAnswers404 { throw NotesAPIError.otherForm }
    return try await server.changes(since: since)
  }

  func putNote(
    id: String, base: SavedVersions, sameAsBase: Bool, content: NoteContent, epoch: String
  ) async throws -> PutNoteOutcome {
    if fault == .everyPathAnswers404 { throw NotesAPIError.otherForm }
    return try await server.putNote(
      id: id, base: base, sameAsBase: sameAsBase, content: content, epoch: epoch)
  }

  func keyring() async throws -> KeyringRead {
    keyringsAsked += 1
    if let (left, act) = beforeRead {
      beforeRead = left > 0 ? (left - 1, act) : nil
      if left == 0 { try await act() }
    }
    if readsHeld {
      readsHeld = false
      heldReads += 1
      await withCheckedContinuation { readGoesOn = $0 }
    }
    switch fault {
    case .keyringReadsFail, .connectionIsLost:
      throw NotesAPIError.network
    case .keyringReadsAnswer500:
      throw NotesAPIError.serverError(500)
    case .everyPathAnswers404:
      throw NotesAPIError.otherForm
    case .none, .keyringPutNeverArrives, .keyringPutAnswerIsLost, .startsBeforeEachKeyringPut,
      .keyringPutIsHeardTwice:
      break
    }
    return try await server.keyring()
  }

  func putKeyring(baseVersion: Int, blob: Data, epoch: String) async throws
    -> PutKeyringOutcome
  {
    keyringPutsAsked += 1
    if let act = beforeKeyringPut {
      beforeKeyringPut = nil
      try await act()
    }
    switch fault {
    case .keyringPutNeverArrives, .connectionIsLost:
      throw NotesAPIError.network
    case .keyringPutAnswerIsLost:
      _ = try await server.putKeyring(baseVersion: baseVersion, blob: blob, epoch: epoch)
      throw NotesAPIError.network
    case .everyPathAnswers404:
      throw NotesAPIError.otherForm
    case .startsBeforeEachKeyringPut:
      try await server.startAgain()
    case .keyringPutIsHeardTwice(let startsBetween):
      _ = try await server.putKeyring(baseVersion: baseVersion, blob: blob, epoch: epoch)
      if startsBetween { try await server.startAgain() }
    case .none, .keyringReadsFail, .keyringReadsAnswer500:
      break
    }
    if putsHeld {
      putsHeld = false
      heldPuts += 1
      await withCheckedContinuation { putGoesOn = $0 }
    }
    let answer = try await server.putKeyring(baseVersion: baseVersion, blob: blob, epoch: epoch)
    if putAnswersHeld {
      putAnswersHeld = false
      heldPuts += 1
      await withCheckedContinuation { putGoesOn = $0 }
      if fault == .connectionIsLost { throw NotesAPIError.network }
    }
    return answer
  }
}

extension EditAnswer {
  fileprivate var isInPlace: Bool {
    if case .written(_, _, replacedIn: nil) = self { true } else { false }
  }
}
