import DMCore
import DMSniff
import DMWeb
import Foundation

/// A plugin's cookies as the app uses them (plan section 9, cookie custody in the proxy): the web engine's store, which
/// its pages see, and, when the local proxy keeps the plugin's HttpOnly cookies (`managed` and
/// `none`), the proxy's `WebProxyCookieVault`. Everything the app does with a plugin's login goes
/// through here (downloads with `cookies: "jar"`, `jar.has`, the login window, signing out, a
/// script's `GM_xmlhttpRequest`), so none of it needs to know where a cookie is kept: an HttpOnly
/// cookie set here goes to the vault, any other to the engine.
///
/// The data is opened on first use: a jar for a plugin that never touches cookies costs nothing.
final class PluginCookieJar: CookieJar, @unchecked Sendable {
    private let profile: @MainActor () -> (any WebProfile)?
    let vault: WebProxyCookieVault?

    init(profile: @escaping @MainActor () -> (any WebProfile)?, vault: WebProxyCookieVault?) {
        self.profile = profile
        self.vault = vault
    }

    func allCookies() async -> [HTTPCookie] {
        await Task { @MainActor in await self.profile()?.cookies() ?? [] }.value + (vault?.allCookies() ?? [])
    }

    func setCookie(_ cookie: HTTPCookie) async {
        if let vault, cookie.isHTTPOnly {
            vault.set(cookie)
            await dropFromEngine(cookie)
        } else {
            vault?.delete(cookie)
            await Task { @MainActor in await self.profile()?.setCookie(cookie) }.value
        }
    }

    func deleteCookie(_ cookie: HTTPCookie) async {
        vault?.delete(cookie)
        await dropFromEngine(cookie)
    }

    private func dropFromEngine(_ cookie: HTTPCookie) async { await Task { @MainActor in await self.profile()?.deleteCookie(cookie) }.value }
}
