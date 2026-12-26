import AppKit
import DMApple
import DMCore
import DMWeb
import SwiftUI
import WebKit

// What the shared code asks of the system, in the Mac's words. App/iOS/System.swift has the same for the iPhone and iPad.

typealias PlatformImage = NSImage

extension Image {
    init(platform image: PlatformImage) { self.init(nsImage: image) }
}

extension PlatformImage {
    static func of(_ image: CGImage) -> PlatformImage { NSImage(cgImage: image, size: .zero) }
}

extension Color {
    /// Of a page, and of what lies on it.
    static let page = Color(nsColor: .windowBackgroundColor)
    static let raised = Color(nsColor: .quaternarySystemFill)
}

@MainActor
enum System {
    static var name: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }
    static let willTerminate = NSApplication.willTerminateNotification
    static let memoryIsShort: Notification.Name? = nil

    static func open(_ url: URL) { NSWorkspace.shared.open(url) }

    static func copy(_ text: String, html: Bool = false) {
        let board = NSPasteboard.general
        board.clearContents()
        if html { board.setString(text, forType: .html) }
        board.setString(text, forType: .string)
    }

    static func copy(_ url: URL) { copy(url.absoluteString) }

    /// Whichever field has the keyboard gives it back.
    static func endEditing() { NSApp.keyWindow?.makeFirstResponder(nil) }

    /// Looks like Safari, so sites (Google sign-in in particular) don't reject an "embedded" browser. Its version is the
    /// system's since macOS 26, and three ahead before.
    static var browserAgent: String {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        return "Version/\(major >= 26 ? major : major + 3).0 Safari/605.1.15"
    }

    /// Where the user finds a file that is saved in the app's own space.
    static func whereabouts(of path: String) -> String { L("Saved to: \(rootName + " \u{203A} " + path)") }

    /// The downloads folder, as the Finder calls it.
    static var rootName: String { FileManager.default.displayName(atPath: layout.downloadsRoot.path) }

    /// Downloads go where a Mac's user looks for them.
    static let layout = StorageLayout(downloadsRoot: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0], supportRoot: StorageLayout.standard().supportRoot)
}

extension BrowserPage {
    /// What it is on screen.
    var view: WKWebView { (self as! WebKitPage).webView }
}

/// A web page as part of a window.
struct WebViewHolder: NSViewRepresentable {
    let page: any BrowserPage
    /// The window goes, and nobody else shows the page yet.
    var left: (() -> Void)?

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.hold(page.view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if coordinator.holder.page.view.superview === view { coordinator.holder.left?() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator {
        let holder: WebViewHolder
        init(_ holder: WebViewHolder) { self.holder = holder }
    }
}

extension NSView {
    /// Shows a web view in all of itself, wherever it was before.
    func hold(_ webView: WKWebView) {
        guard webView.superview !== self else { return }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width, .height]
        webView.frame = bounds
        addSubview(webView)
    }
}

extension View {
    /// How large a window over the others is. Without this it is as small as its rows can get.
    func sheetSize(_ width: CGFloat = 500, _ height: CGFloat = 520) -> some View { frame(minWidth: width, idealWidth: width, minHeight: height, idealHeight: height) }

    /// The sign-in window.
    func signsIn(_ request: Binding<LoginRequest?>) -> some View { modifier(SignInWindow(request: request)) }
}

private struct SignInWindow: ViewModifier {
    @Environment(\.windows) private var windows
    @Binding var request: LoginRequest?

    func body(content: Content) -> some View {
        content.onChange(of: request?.id) {
            guard let now = request else { return }
            request = nil
            windows?.signIn(now)
        }
    }
}

/// The rows of a page.
struct Rows<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View { GroupedForm { content } }
}

// MARK: What the shared code says to iOS only

enum KeyboardKind { case `default`, URL, decimalPad, numberPad, numbersAndPunctuation, asciiCapable }
enum BarTitleMode { case inline, large }
enum Capitals { case never }
typealias UIKeyboardType = KeyboardKind
enum EditMode {
    case inactive, active
    var isEditing: Bool { self == .active }
}

extension EnvironmentValues {
    @Entry var editMode: Binding<EditMode>?
}

/// Rows are moved and deleted without a mode for it.
struct EditButton: View {
    var body: some View { EmptyView() }
}

extension View {
    /// The window has it.
    func sidebarButton() -> some View { self }
    func navigationBarTitleDisplayMode(_ mode: BarTitleMode) -> some View { self }
    func keyboardType(_ kind: KeyboardKind) -> some View { self }
    func textInputAutocapitalization(_ capitals: Capitals?) -> some View { self }
}

extension SearchFieldPlacement {
    static let always = SearchFieldPlacement.automatic
}
