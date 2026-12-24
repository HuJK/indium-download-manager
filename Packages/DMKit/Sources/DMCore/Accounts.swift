import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Signing in to a plugin's sites (plan sections 1.7 and 9). The login window is the app's; this file
// only knows how to read the plugin's declaration against the cookies in its website data.

extension PluginAccount {
    /// The cookie that says the user is signed in, from `doneWhenCookie`: "name" (a cookie of the
    /// start page's site) or "host:name". A colon cannot be part of a cookie name, so it is unambiguous.
    public var doneCookie: (host: String?, name: String)? {
        guard let rule = doneWhenCookie?.trimmingCharacters(in: .whitespaces), !rule.isEmpty else { return nil }
        if let colon = rule.lastIndex(of: ":") {
            let host = rule[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let name = rule[rule.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : (host.isEmpty ? nil : host, name)
        }
        return (nil, rule)
    }

    /// The host the account belongs to: the cookie rule's host, else the start page's.
    public var siteHost: String? {
        if let host = doneCookie?.host { return host }
        return start.flatMap(URL.init(string:))?.host?.lowercased()
    }

    /// Whether these cookies (the plugin's website data) show the user signed in. Nil when the plugin
    /// declared no `doneWhenCookie`: the app cannot tell, and the login window is closed by the user.
    public func isSignedIn(cookies: [HTTPCookie], now: Date = Date()) -> Bool? {
        guard doneCookie != nil, siteHost != nil else { return nil }
        return doneCookieValue(cookies: cookies, now: now) != nil
    }

    /// The value of the cookie that says the user is signed in, if it is there and not expired. The
    /// login window watches it change, so signing in again over an old session is noticed too.
    public func doneCookieValue(cookies: [HTTPCookie], now: Date = Date()) -> String? {
        guard let rule = doneCookie, let host = siteHost else { return nil }
        return cookies.first { cookie in
            guard cookie.name == rule.name, !cookie.value.isEmpty else { return false }
            if let expiry = cookie.expiresDate, expiry <= now { return false }
            return Self.sameSite(cookie.domain, host)
        }?.value
    }

    /// The cookies signing out removes: every cookie of the account's site.
    public func owns(_ cookie: HTTPCookie) -> Bool {
        guard let host = siteHost else { return false }
        return Self.sameSite(cookie.domain, host)
    }

    /// Whether a cookie domain and a host are the same site: same last two labels (three when the
    /// second-level label is a common one under a country code, as in example.co.uk or example.com.tw).
    /// An approximation of the public suffix list, enough to tie login.example.com to .example.com.
    public static func sameSite(_ cookieDomain: String, _ host: String) -> Bool {
        site(of: cookieDomain) == site(of: host)
    }

    static func site(of host: String) -> String {
        var name = host.lowercased()
        while name.hasPrefix(".") { name.removeFirst() }
        if name.hasSuffix(".") { name.removeLast() }
        // IP addresses and single labels are their own site.
        if name.contains(":") || name.split(separator: ".").allSatisfy({ $0.allSatisfy(\.isNumber) }) { return name }
        let labels = name.split(separator: ".")
        guard labels.count > 2 else { return name }
        let secondLevel: Set<Substring> = ["co", "com", "net", "org", "ac", "gov", "edu", "ne", "or", "go", "gr", "ad", "lg"]
        let keep = labels.last!.count == 2 && secondLevel.contains(labels[labels.count - 2]) ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }
}

extension PluginManifest {
    /// The account an `account` id names; nil (or a name not declared) means the first one.
    public func account(_ id: String?) -> PluginAccount? {
        guard let accounts, !accounts.isEmpty else { return nil }
        return accounts.first { $0.id == id } ?? accounts[0]
    }

    /// `settings` fields of type `account` that must be signed in (`required`).
    public var requiredAccountFields: [PluginField] {
        (settings ?? []).filter { $0.kind == .account && $0.required == true }
    }
}

/// A plugin's operation logic can't go on until the user does something the app knows how to ask
/// for (plan section 7: resolve returns "Setup Needed"): sign in, or fill in its settings. The new-task
/// window opens the login window or the settings page, then tries again.
public struct PluginNeedsUser: Error, LocalizedError, Sendable {
    public enum Kind: Hashable, Sendable {
        /// The account id (nil: the plugin's first account).
        case login(String?)
        case settings
    }

    public var pluginID: String
    public var pluginName: String
    public var kind: Kind
    /// The plugin's own words, if it gave any.
    public var message: String?

    public init(pluginID: String, pluginName: String, kind: Kind, message: String? = nil) {
        self.pluginID = pluginID
        self.pluginName = pluginName
        self.kind = kind
        self.message = message
    }

    public var errorDescription: String? {
        if let message, !message.isEmpty { return message }
        switch kind {
        case .login: return L("\"\(pluginName)\" needs you to sign in")
        case .settings: return L("\"\(pluginName)\" needs to be set up")
        }
    }
}
