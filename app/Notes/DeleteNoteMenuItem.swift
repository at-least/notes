#if os(macOS)
  import SwiftUI

  extension FocusedValues {
    /// Set by the Notes window alone: there while that is the key window, and nil under another window or with the Notes
    /// window minimized or closed. A plain value, not the model (AppRootView says what an observable one did).
    @Entry var isNotesWindow: Bool?
  }

  /// The menu is there whatever window is in front, and a delete whose Undo is out of sight is not offered.
  ///
  /// No key, and no onDeleteCommand, which answers the Delete key: a key held down is sent over and over, each delete
  /// selects the next note, and Undo brings the last one back alone.
  struct DeleteNoteMenuItem: View {
    let model: AppModel?
    @FocusedValue(\.isNotesWindow) private var isNotesWindow

    var body: some View {
      Button("Delete Note") {
        model?.pressDeleteOfTheSelectedNote()
      }
      .disabled(
        !Decisions.offersDeleteNote(
          isNotesWindowTheKeyOne: isNotesWindow, canDeleteANote: model?.isDeleteNoteEnabled))
    }
  }
#endif
