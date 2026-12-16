import Foundation

#if canImport(SwiftUI)
    import SwiftUI

    struct RavenScreenModifier: ViewModifier {
        let name: String
        let props: [String: Any]

        func body(content: Content) -> some View {
            content.onAppear { Raven.screen(name, props: props) }
        }
    }

    public extension View {
        /// Records a `$screen` event named `name` each time this view
        /// appears. The SwiftUI way to name screens; it works whatever
        /// `RavenOptions.trackScreens` says, because it is explicit.
        func ravenScreen(_ name: String, props: [String: Any] = [:]) -> some View {
            modifier(RavenScreenModifier(name: name, props: props))
        }
    }
#endif

#if os(iOS)
    import ObjectiveC
    import UIKit

    /// The opt-in `viewDidAppear` swizzle (`RavenOptions
    /// .swizzleViewControllers`). Off by default. Container controllers and
    /// UIKit's own classes are skipped, so a pushed screen is reported once
    /// under the app's class name.
    enum RavenScreenSwizzle {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var installed = false

        static func install() {
            lock.lock()
            defer { lock.unlock() }
            guard !installed,
                  let original = class_getInstanceMethod(
                      UIViewController.self,
                      #selector(UIViewController.viewDidAppear(_:))
                  ),
                  let replacement = class_getInstanceMethod(
                      UIViewController.self,
                      #selector(UIViewController.evolvRaven_viewDidAppear(_:))
                  )
            else { return }
            method_exchangeImplementations(original, replacement)
            installed = true
        }

        static func report(_ controller: UIViewController) {
            if controller is UINavigationController
                || controller is UITabBarController
                || controller is UIPageViewController
                || controller is UISplitViewController {
                return
            }
            let name = String(describing: type(of: controller))
            if name.hasPrefix("UI") || name.hasPrefix("_") { return }
            Raven.screen(name)
        }
    }

    extension UIViewController {
        @objc func evolvRaven_viewDidAppear(_ animated: Bool) {
            // After the exchange this calls UIKit's original.
            evolvRaven_viewDidAppear(animated)
            RavenScreenSwizzle.report(self)
        }
    }
#endif
