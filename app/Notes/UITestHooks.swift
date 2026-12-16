import Foundation

#if DEBUG
  struct UITestHooks: Equatable, Sendable {
    private static let tempStoreFlag = "-uitest-temp-store"
    private static let undoOfferEndsFlag = "-uitest-undo-offer-ends"

    let tempStoreDirectory: URL
    /// A delete's Undo stays longer than any test takes, so that no test presses it against the app's clock; it ends
    /// for the test that gives the flag, which looks at that end, after the time a slow machine needs to see it stand.
    let undoOffer: Duration

    var keychainServiceSuffix: String {
      "." + tempStoreDirectory.lastPathComponent
    }

    init?(launchArguments arguments: [String]) {
      guard let index = arguments.firstIndex(of: Self.tempStoreFlag),
        arguments.indices.contains(index + 1)
      else {
        return nil
      }
      tempStoreDirectory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
      undoOffer =
        arguments.contains(Self.undoOfferEndsFlag) ? .seconds(20) : .seconds(3_600)
    }
  }
#endif
