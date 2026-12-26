import AppKit
import DMCore
import SwiftUI
import WebKit

/// Web views nobody looks at, and pages' questions.
@MainActor
enum Screens {
    /// Keeps a page's web view running while nobody looks at it. WebKit slows a page down that is in no window, or in one
    /// that others cover: this one lies over all of them, and nothing of it can be seen or clicked.
    static func park(_ webView: WKWebView, size: CGSize? = nil) {
        let size = size ?? webView.bounds.size
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = []
        webView.frame = CGRect(origin: .zero, size: size.width > 1 && size.height > 1 ? size : CGSize(width: 1280, height: 800))
        lot.contentView?.addSubview(webView)
        lot.orderFrontRegardless()
    }

    private static let lot: NSWindow = {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.isExcludedFromWindowsMenu = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.contentView = NSView(frame: window.contentLayoutRect)
        window.setAccessibilityElement(false)
        return window
    }()

    /// A page's question to the user. False: nobody could be asked.
    /// - Parameter buttons: their names, and what each answers.
    static func ask(_ message: String, title: String?, buttons: [(String, Bool)], over webView: WKWebView?) async -> Bool {
        let own = webView?.window
        guard let window = (own === lot ? nil : own) ?? NSApp.keyWindow ?? NSApp.mainWindow else { return false }
        let alert = NSAlert()
        alert.messageText = title ?? message
        if title != nil { alert.informativeText = message }
        // The first is the one for Return.
        let ordered = buttons.sorted { $0.1 && !$1.1 }
        for (name, value) in ordered {
            let button = alert.addButton(withTitle: name)
            if !value { button.keyEquivalent = "\u{1b}" }
        }
        let answer = await alert.beginSheetModal(for: window)
        let index = answer.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return ordered.indices.contains(index) && ordered[index].1
    }
}

/// A window of the app's besides the main one and the settings.
@MainActor
final class AppWindow: NSObject, NSWindowDelegate {
    /// They live as long as they are open.
    private static var open: Set<AppWindow> = []
    let window: NSWindow
    private let closed: () -> Void
    /// The user wants to close it; false: it stays.
    var mayClose: () -> Bool = { true }

    /// - Parameter name: remembers its place and size under this.
    convenience init(_ title: String, size: CGSize, name: String? = nil, content: some View, closed: @escaping () -> Void = {}) {
        self.init(title, size: size, name: name, view: nil, closed: closed)
        // A web page has no size of its own: a window around one would shrink to its toolbar.
        let sized = content.frame(minWidth: min(size.width, 360), idealWidth: size.width, maxWidth: .infinity,
                                  minHeight: min(size.height, 280), idealHeight: size.height, maxHeight: .infinity)
        let host = NSHostingController(rootView: sized.environment(\.closeWindow) { [weak self] in self?.close() })
        host.sceneBridgingOptions = [.toolbars, .title]
        host.sizingOptions = [.minSize]
        window.contentViewController = host
        window.setContentSize(size)
        window.center()
        if let name { window.setFrameAutosaveName(name) }
    }

    init(_ title: String, size: CGSize, name: String? = nil, view: NSView?, closed: @escaping () -> Void = {}) {
        self.closed = closed
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        super.init()
        if let view { window.contentView = view }
        window.title = title
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unified
        window.delegate = self
        window.setContentSize(size)
        window.center()
        if let name { window.setFrameAutosaveName(name) }
    }

    func show() {
        Self.open.insert(self)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func close() { window.close() }

    func windowShouldClose(_ sender: NSWindow) -> Bool { mayClose() }

    func windowWillClose(_ notification: Notification) {
        guard Self.open.remove(self) != nil else { return }
        closed()
        // Its web pages and players end with it.
        window.contentViewController = nil
        window.contentView = nil
    }
}

/// A window that stays until its question is answered.
@MainActor
final class FloatingScreen {
    private let screen: AppWindow

    init(_ content: some View) {
        screen = AppWindow("", size: CGSize(width: 520, height: 560), content: content)
        // Its own "Cancel" answers.
        screen.window.styleMask.remove([.closable, .miniaturizable])
    }

    func show() { screen.show() }
    func close() { screen.close() }
}
