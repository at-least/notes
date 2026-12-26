import AppKit
import NotesCrypto
import NotesSync
import SwiftUI
import Testing

@testable import Notes

@MainActor
@Suite(.temporaryFolder)
struct WindowsAndMenuTests {
  /// SwiftUI's menu is there only in an app that runs, so what is asked is the decision that the item is switched by.
  @Test
  func deleteNoteIsOffWhileTheNotesWindowIsNotTheKeyOneAndWhileNoNoteCanBeDeleted() async throws {
    #expect(!Decisions.offersDeleteNote(isNotesWindowTheKeyOne: true, canDeleteANote: nil))
    let notes = try await NotesOnAMac()
    func isOffered(_ isNotesWindowTheKeyOne: Bool?) -> Bool {
      Decisions.offersDeleteNote(
        isNotesWindowTheKeyOne: isNotesWindowTheKeyOne,
        canDeleteANote: notes.model.isDeleteNoteEnabled)
    }
    #expect(!isOffered(true), "there is no note to delete")
    _ = try await notes.note("A")
    #expect(isOffered(true))
    #expect(!isOffered(nil), "another window is in front, and the delete's Undo is out of sight")
    notes.model.select(nil)
    #expect(!isOffered(true), "no note is selected")
  }

  /// What the item's button is to its style: SwiftUI makes no button of AppKit's and no accessibility of one outside a
  /// menu of an app that runs.
  private func isEnabled(_ item: some View) async throws -> Bool {
    let window = windowNeverShown()
    var seen: [Bool] = []
    window.contentView = NSHostingView(rootView: item.buttonStyle(EnabledSeen { seen.append($0) }))
    try await waitUntil("the item's button") {
      window.contentView?.layoutSubtreeIfNeeded()
      return !seen.isEmpty
    }
    return seen.last == true
  }

  /// With no model, while the store opens or did not open, the window that the item opens is empty.
  @Test
  func changePasswordIsOffWhileNoStoreIsOpen() async throws {
    #expect(try await !isEnabled(ChangePasswordMenuItem(model: nil)))
    let notes = try await NotesOnAMac()
    #expect(try await isEnabled(ChangePasswordMenuItem(model: notes.model)))
  }

  private func stands(_ model: AppModel) -> Bool {
    Decisions.changePasswordWindowStands(
      Decisions.changePasswordPane(model.route), form: model.changeForm)
  }

  /// The window itself, never shown: it opens the model's form as it comes, and closes it as it goes.
  private func openWindow(of model: AppModel) async throws -> NSWindow {
    let window = windowNeverShown()
    window.contentView = NSHostingView(rootView: ChangePasswordWindow(model: model))
    try await waitUntil("the form") {
      window.contentView?.layoutSubtreeIfNeeded()
      return model.changeForm?.isShown == true
    }
    return window
  }

  @Test
  func theChangePasswordWindowClosesAsTheChangeFinishesAndStandsAsOneFails() async throws {
    let notes = try await NotesOnAMac()
    let window = try await openWindow(of: notes.model)
    #expect(stands(notes.model))
    await notes.model.changePassword(current: "wrong", new: "pw2")
    #expect(notes.model.changeForm?.failure == .wrongPassword)
    #expect(stands(notes.model), "the window closed over the sentence of a change that failed")

    await notes.model.changePassword(current: NotesOnAMac.password, new: "pw2")
    #expect(!stands(notes.model))
    #expect(notes.model.attentionLine == nil, "the end was seen, and is said once more")
    withExtendedLifetime(window) {}
  }

  @Test
  func theChangePasswordWindowClosesAsTheSessionEndsAndSaysWhyThereIsNoForm() async throws {
    let notes = try await NotesOnAMac()
    let window = try await openWindow(of: notes.model)
    notes.forgetTheKey()
    await notes.model.syncNow()
    #expect(!stands(notes.model))
    #expect(
      Decisions.changePasswordPane(notes.model.route) == .unavailable(.changePasswordNeedsUnlock))
    withExtendedLifetime(window) {}
  }

  @Test
  func aChangeWhoseWindowIsClosedGoesOnAndTheNotesScreenSaysHowItEnded() async throws {
    let notes = try await NotesOnAMac()
    let id = try await notes.note("secret")
    try await notes.lock()
    let window = try await openWindow(of: notes.model)
    await notes.recordPuts.close()
    let change = Task {
      await notes.model.changePassword(current: NotesOnAMac.password, new: "pw2")
    }
    try await waitUntil("the send of the new password") { await notes.recordPuts.heldCount == 1 }

    window.contentView = nil
    try await waitUntil("the form's end") { notes.model.changeForm?.isShown == false }
    #expect(notes.model.changeForm?.isWorking == true, "the close of the window ended the change")
    await notes.recordPuts.open()
    await change.value
    #expect(try await notes.lockedText(of: id, under: "pw2") == "secret")
    #expect(notes.model.attentionLine == .passwordChanged)
  }
}

private struct EnabledSeen: PrimitiveButtonStyle {
  let see: @MainActor (Bool) -> Void

  init(_ see: @escaping @MainActor (Bool) -> Void) { self.see = see }

  func makeBody(configuration: Configuration) -> some View { Look(see: see) }

  private struct Look: View {
    let see: @MainActor (Bool) -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
      see(isEnabled)
      return Color.clear
    }
  }
}
