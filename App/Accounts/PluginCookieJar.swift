import Foundation
import WebKit
import DMCore
import DMApple
import DMSniff

/// A plugin's cookies as the app uses them (plan section 9, cookie custody in the proxy): WebKit's store, which
/// its web views see, and, when the local proxy keeps the plugin's HttpOnly cookies (`managed` and
/// `none`), the proxy's `WebProxyCookieVault`. Everything the app does with a plugin's login goes
/// through here (downloads with `cookies: "jar"`, `jar.has`, the login window, signing out, a
/// script's `GM_xmlhttpRequest`), so none of it needs to know where a cookie is kept: an HttpOnly
/// cookie set here goes to the vault, any other to WebKit.
final class PluginCookieJar: CookieJar, @unchecked Sendable {
    private let webKit: WebKitCookieJar
    let vault: WebProxyCookieVault?

    init(store: @escaping @MainActor () -> WKWebsiteDataStore, vault: WebProxyCookieVault?) {
        webKit = WebKitCookieJar(store)
        self.vault = vault
    }

    func allCookies() async -> [HTTPCookie] {
        await webKit.allCookies() + (vault?.allCookies() ?? [])
    }

    func setCookie(_ cookie: HTTPCookie) async {
        if let vault, cookie.isHTTPOnly {
            vault.set(cookie)
            await webKit.deleteCookie(cookie)
        } else {
            vault?.delete(cookie)
            await webKit.setCookie(cookie)
        }
    }

    func deleteCookie(_ cookie: HTTPCookie) async {
        vault?.delete(cookie)
        await webKit.deleteCookie(cookie)
    }
}
