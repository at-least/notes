import NotesLog
import SwiftUI

extension View {
  /// Runs `focus` once the screen or sheet that holds this view has finished coming in, at once when nothing slides
  /// in.
  ///
  /// Not as the form appears: on iOS a field focused while its sheet still slides in moves the keyboard into the
  /// sheet's ScrollView, and a late autocorrection of the keyboard there lays out its bar while SwiftUI draws the
  /// sheet's glass off the main thread; the two threads can wait on each other's lock for good (an iPhone 17 Pro
  /// simulator of GitHub's, iOS 27.2, 2026-12-18: the main thread in `HostingScrollView.PlatformContainer.next` under
  /// `pushAutocorrections`, SwiftUI's AsyncRenderer in `SDFLayer.update`). macOS has no keyboard on the screen.
  func takesFirstFocus(_ focus: @escaping () -> Void) -> some View {
    #if os(iOS)
      background { ArrivalProbe(arrived: focus) }
    #else
      onAppear(perform: focus)
    #endif
  }
}

#if os(iOS)
  /// UIKit tells a view controller that it appeared once the presentation or push that brought it in has ended, and
  /// at once when none ran.
  private struct ArrivalProbe: UIViewControllerRepresentable {
    let arrived: () -> Void

    func makeUIViewController(context: Context) -> Probe {
      Probe(arrived: arrived)
    }

    func updateUIViewController(_ probe: Probe, context: Context) {
      probe.arrived = arrived
    }

    final class Probe: UIViewController {
      var arrived: () -> Void
      private var hasArrived = false

      init(arrived: @escaping () -> Void) {
        self.arrived = arrived
        super.init(nibName: nil, bundle: nil)
      }

      @available(*, unavailable)
      required init?(coder: NSCoder) {
        stopTheProgram("init(coder:) was called on ArrivalProbe.Probe, which is made in code alone")
      }

      override func loadView() {
        view = UIView()
        view.isUserInteractionEnabled = false
      }

      override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // once, as onAppear: a sheet over the form that goes again makes its controller appear again
        guard !hasArrived else { return }
        hasArrived = true
        arrived()
      }
    }
  }
#endif
