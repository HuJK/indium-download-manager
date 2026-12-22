import DMCore
import Foundation
import WebKit

/// A plugin's login data on Apple platforms (plan section 9): the cookie store of the plugin's own
/// WebKit website data, the same one its browser, pages and login window use. So a sign-in in the
/// login window is what `fetch(..., { credentials: "jar" })` and `cookies: "jar"` tasks send.
///
/// The store is made on first use: building a jar for a plugin that never touches cookies costs nothing.
/// WebKit's cookie store lives on the main thread; every call hops there.
public final class WebKitCookieJar: CookieJar, @unchecked Sendable {
    private let resolve: @MainActor () -> WKWebsiteDataStore

    public init(_ resolve: @escaping @MainActor () -> WKWebsiteDataStore) {
        self.resolve = resolve
    }

    public func allCookies() async -> [HTTPCookie] {
        await Task { @MainActor in await self.resolve().httpCookieStore.allCookies() }.value
    }

    public func setCookie(_ cookie: HTTPCookie) async {
        await Task { @MainActor in await self.resolve().httpCookieStore.setCookie(cookie) }.value
    }

    public func deleteCookie(_ cookie: HTTPCookie) async {
        await Task { @MainActor in await self.resolve().httpCookieStore.deleteCookie(cookie) }.value
    }
}
