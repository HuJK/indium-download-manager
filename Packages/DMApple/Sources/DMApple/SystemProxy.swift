import CFNetwork
import Foundation

/// The proxy in the system's settings, for a client that is not the system's (libcurl).
public enum SystemProxy {
    /// Its address; "" when there is none, or when a script would have to say (PAC).
    public static func address(for url: URL) -> String {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
              let list = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[CFString: Any]] else { return "" }
        return list.lazy.compactMap(address).first ?? ""
    }

    static func address(_ proxy: [CFString: Any]) -> String? {
        let type = proxy[kCFProxyTypeKey] as? String
        if type == kCFProxyTypeNone as String { return "" }
        guard let host = proxy[kCFProxyHostNameKey] as? String, !host.isEmpty else { return nil }
        // An "HTTPS proxy" is an HTTP one for https addresses; it is not spoken to with TLS.
        let scheme: String
        if type == kCFProxyTypeHTTP as String || type == kCFProxyTypeHTTPS as String {
            scheme = "http"
        } else if type == kCFProxyTypeSOCKS as String {
            scheme = "socks5h"
        } else {
            return nil
        }
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host.contains(":") ? "[\(host)]" : host
        parts.port = proxy[kCFProxyPortNumberKey] as? Int
        parts.user = proxy[kCFProxyUsernameKey] as? String
        parts.password = proxy[kCFProxyPasswordKey] as? String
        return parts.string
    }
}
