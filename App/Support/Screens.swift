import UIKit
import WebKit

/// The app's window, and what is on top of it.
@MainActor
enum Screens {
    static var window: UIWindow? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }

    static var top: UIViewController? {
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    /// Presents once nothing on top is still coming or going (UIKit drops what is presented meanwhile), and no alert is
    /// open (what is over an alert goes with it).
    /// - Parameter wanted: asked just before; false: it is not needed any more.
    static func present(_ controller: UIViewController, if wanted: @escaping @MainActor () -> Bool) {
        Task {
            while wanted() {
                if let top, !(top is UIAlertController), top.presentedViewController == nil, top.transitionCoordinator == nil, !top.isBeingPresented, !top.isBeingDismissed {
                    return top.present(controller, animated: true)
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Takes it off the screen with whatever is over it, also when it is only just coming: UIKit ignores that.
    static func dismiss(_ controller: UIViewController) {
        Task {
            while controller.isBeingPresented { try? await Task.sleep(for: .milliseconds(50)) }
            controller.presentingViewController?.dismiss(animated: true)
        }
    }

    /// Keeps a page's web view in the window behind everything while nobody looks at it: out of a window WebKit
    /// slows its page down (timers, rendering), which breaks players and bot checks.
    static func park(_ webView: WKWebView, size: CGSize? = nil) {
        guard let window else { return }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        webView.frame = CGRect(origin: .zero, size: size ?? window.bounds.size)
        window.insertSubview(webView, at: 0)
    }
}
