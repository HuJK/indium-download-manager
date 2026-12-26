import SwiftUI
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

    /// A page's question to the user. False: nobody could be asked.
    /// - Parameter buttons: their names, and what each answers.
    static func ask(_ message: String, title: String?, buttons: [(String, Bool)]) async -> Bool {
        guard let top else { return false }
        return await withCheckedContinuation { continuation in
            let answer = Answer(continuation)
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            for (title, value) in buttons {
                alert.addAction(UIAlertAction(title: title, style: value ? .default : .cancel) { _ in answer.give(value) })
            }
            top.present(alert, animated: true)
        }
    }

    /// An alert's: no when it goes without one, because the screen under it closed or it never came up.
    private final class Answer {
        private var waiting: CheckedContinuation<Bool, Never>?
        init(_ waiting: CheckedContinuation<Bool, Never>) { self.waiting = waiting }
        deinit { waiting?.resume(returning: false) }
        func give(_ value: Bool) {
            waiting?.resume(returning: value)
            waiting = nil
        }
    }
}

/// A screen over whatever is showing, which stays until it is put away: nothing is answered by a swipe.
@MainActor
final class FloatingScreen {
    private let sheet: Sheet
    private var isWanted = true

    init(_ content: some View) {
        sheet = Sheet(rootView: AnyView(content))
        sheet.isModalInPresentation = true
        // What was under it closed, and it went along.
        sheet.onGone = { [weak self] in if self?.isWanted == true { self?.show() } }
    }

    func show() { Screens.present(sheet) { self.isWanted } }

    func close() {
        isWanted = false
        Screens.dismiss(sheet)
    }

    private final class Sheet: UIHostingController<AnyView> {
        var onGone: (() -> Void)?

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            // Something over the whole screen covers it, or it is off for good: known once UIKit is through.
            Task { if presentingViewController == nil { onGone?() } }
        }
    }
}
