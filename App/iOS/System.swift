import DMApple
import DMCore
import DMWeb
import SwiftUI
import UniformTypeIdentifiers
import WebKit

// What the shared code asks of the system, in the iPhone's and iPad's words. App/Mac/System.swift has the same for the Mac:
// whoever brings the app to another system starts with these.

typealias PlatformImage = UIImage

extension Image {
    init(platform image: PlatformImage) { self.init(uiImage: image) }
}

extension PlatformImage {
    static func of(_ image: CGImage) -> PlatformImage { UIImage(cgImage: image) }
}

extension Color {
    /// Of a page, and of what lies on it.
    static let page = Color(.systemBackground)
    static let raised = Color(.secondarySystemBackground)
}

@MainActor
enum System {
    static var name: String { "iOS \(UIDevice.current.systemVersion)" }
    static let willTerminate = UIApplication.willTerminateNotification
    static let memoryIsShort: Notification.Name? = UIApplication.didReceiveMemoryWarningNotification

    static func open(_ url: URL) { UIApplication.shared.open(url) }

    static func copy(_ text: String, html: Bool = false) {
        guard html else { return UIPasteboard.general.string = text }
        UIPasteboard.general.setItems([[UTType.html.identifier: text, UTType.plainText.identifier: text]])
    }

    static func copy(_ url: URL) { UIPasteboard.general.url = url }

    /// Whichever field has the keyboard gives it back.
    static func endEditing() { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }

    /// Looks like Safari, so sites (Google sign-in in particular) don't reject an "embedded" browser.
    static var browserAgent: String {
        let major = UIDevice.current.systemVersion.split(separator: ".").first ?? "17"
        return "Version/\(major).0 Mobile/15E148 Safari/604.1"
    }

    static let layout = StorageLayout.standard()
    /// What the user knows the folder of the downloads by: the Files app has it under the app's name.
    static let rootName = BuildFlavor.appName

    /// Where the user finds a file that is saved in the app's own space.
    static func whereabouts(of path: String) -> String { L("Saved to: Files app > On My \(UIDevice.current.model) > \(BuildFlavor.appName) > \(path)") }
}

extension BrowserPage {
    /// What it is on screen.
    var view: WKWebView { (self as! WebKitPage).webView }
}

/// A web page as part of a screen.
struct WebViewHolder: UIViewRepresentable {
    let page: any BrowserPage
    /// The screen goes, and nobody else shows the page yet.
    var left: (() -> Void)?

    func makeUIView(context: Context) -> UIView {
        let view = UIView(), webView = page.view
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.isUserInteractionEnabled = true
        webView.accessibilityElementsHidden = false
        webView.frame = view.bounds
        view.addSubview(webView)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        if coordinator.holder.page.view.superview === view { coordinator.holder.left?() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator {
        let holder: WebViewHolder
        init(_ holder: WebViewHolder) { self.holder = holder }
    }
}

extension View {
    /// How large a window over the others is: the system's business here.
    func sheetSize(_ width: CGFloat = 0, _ height: CGFloat = 0) -> some View { self }

    /// The sign-in window.
    func signsIn(_ request: Binding<LoginRequest?>) -> some View {
        modifier(SignInSheet(request: request))
    }
}

private struct SignInSheet: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var request: LoginRequest?

    func body(content: Content) -> some View {
        content.sheet(item: $request) { LoginView(request: $0).environment(model) }
    }
}

/// The rows of a page.
struct Rows<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View { List { content } }
}

extension SearchFieldPlacement {
    /// It does not go away when the list moves.
    static let always = SearchFieldPlacement.navigationBarDrawer(displayMode: .always)
}
