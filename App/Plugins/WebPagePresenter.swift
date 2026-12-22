import UIKit
import WebKit
import DMApple
import DMRuntime

/// Puts the pages plugins open (Gopeed's `runtime.webview`) on screen.
/// - Visible pages: a sheet over whatever is showing, so the user can sign in or pass a check.
///   Closing the sheet tells the plugin (`closed` with reason "user").
/// - Headless pages: in the key window behind everything. WebKit throttles timers and rendering of
///   views that are not in a window, which breaks bot checks such as YouTube's.
@MainActor
final class WebPagePresenter: PluginWebPagePresenter {
    private var sheets: [ObjectIdentifier: UIViewController] = [:]

    func show(_ page: PluginWebPage) {
        let controller = WebPageController(page: page)
        let navigation = UINavigationController(rootViewController: controller)
        navigation.presentationController?.delegate = controller
        sheets[ObjectIdentifier(page)] = navigation
        Self.topController()?.present(navigation, animated: true)
    }

    func attachHidden(_ page: PluginWebPage) {
        guard let window = Self.keyWindow() else { return }
        let view = page.webView
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.frame = CGRect(origin: .zero, size: view.frame.size)
        window.insertSubview(view, at: 0)
    }

    func remove(_ page: PluginWebPage) {
        if let sheet = sheets.removeValue(forKey: ObjectIdentifier(page)), sheet.presentingViewController != nil {
            sheet.dismiss(animated: true)
        }
        page.webView.removeFromSuperview()
    }

    private static func keyWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow) ?? windows.first
    }

    private static func topController() -> UIViewController? {
        var top = keyWindow()?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }
}

/// A visible plugin page with a close button.
private final class WebPageController: UIViewController, UIAdaptivePresentationControllerDelegate {
    private let page: PluginWebPage

    init(page: PluginWebPage) {
        self.page = page
        super.init(nibName: nil, bundle: nil)
        title = page.options.title.isEmpty ? "網頁" : page.options.title
        navigationItem.prompt = "插件開啟的網頁"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.page.close(byUser: true) })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let webView = page.webView
        webView.isUserInteractionEnabled = true
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// Swiped down: the user closed the page.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        page.close(byUser: true)
    }
}
