#if os(macOS)
  import AppKit

  /// AppKit ends the program as soon as it is asked to, over the writes still under way.
  final class QuitAfterTheWriting: NSObject, NSApplicationDelegate {
    var model: AppModel?
    /// A test takes it over: AppKit's ends the program that it is called in.
    var endTheProgram: @MainActor (NSApplication) -> Void = {
      $0.reply(toApplicationShouldTerminate: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
      guard let writing = model?.finishWritingBeforeQuit() else { return .terminateNow }
      Task {
        await writing.value
        endTheProgram(sender)
      }
      return .terminateLater
    }
  }
#endif
