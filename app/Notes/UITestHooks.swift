import Foundation
import NotesCrypto

#if DEBUG
  struct UITestHooks: Equatable, Sendable {
    private static let tempStoreFlag = "-uitest-temp-store"
    private static let undoOfferEndsFlag = "-uitest-undo-offer-ends"
    private static let passwordSetUpFlag = "-uitest-password-set-up"

    let tempStoreDirectory: URL
    /// A delete's Undo stays longer than any test takes, so that no test presses it against the app's clock; it ends
    /// for the test that gives the flag, which looks at that end, after the time a slow machine needs to see it stand.
    let undoOffer: Duration
    /// The password `UITestPasswordSetUp` sets up before this launch opens its store; nil sets none up.
    let passwordToSetUp: Password?

    var keychainServiceSuffix: String {
      "." + tempStoreDirectory.lastPathComponent
    }

    init?(launchArguments arguments: [String]) {
      func value(of flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1)
        else { return nil }
        return arguments[index + 1]
      }
      guard let directory = value(of: Self.tempStoreFlag) else { return nil }
      tempStoreDirectory = URL(fileURLWithPath: directory, isDirectory: true)
      passwordToSetUp = value(of: Self.passwordSetUpFlag).map { Password($0) }
      undoOffer =
        arguments.contains(Self.undoOfferEndsFlag) ? .seconds(20) : .seconds(3_600)
    }
  }
#endif
