import DMCore
import DMRuntime
import DMWeb
import SwiftUI

/// Puts the pages plugins open (Gopeed's `runtime.webview`) on screen: each in a window. Closing it tells the plugin
/// (`closed` with reason "user").
@MainActor
final class WebPagePresenter: PluginWebPagePresenter {
    private var windows: [ObjectIdentifier: AppWindow] = [:]

    func show(_ page: PluginWebPage) {
        let title = page.options.title.isEmpty ? L("Page") : page.options.title
        let window = AppWindow(title, size: CGSize(width: 900, height: 700), content: WebViewHolder(page: page.web)) { [weak self, weak page] in
            guard let self, let page, windows.removeValue(forKey: ObjectIdentifier(page)) != nil else { return }
            page.close(byUser: true)
        }
        window.window.subtitle = L("Page opened by a plug-in")
        windows[ObjectIdentifier(page)] = window
        window.show()
    }

    func remove(_ page: PluginWebPage) {
        windows.removeValue(forKey: ObjectIdentifier(page))?.close()
        page.web.view.removeFromSuperview()
    }
}
