import WebKit

extension WKNavigationActionPolicy {
    /// `.allow`, in this web view: no other app that takes links to the site (universal links) opens instead. WebKit's
    /// `_WKNavigationActionPolicyAllowWithoutTryingAppLink`, which has no public name; Firefox for iOS writes it like this, too.
    public static let allowHere = WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow
}
