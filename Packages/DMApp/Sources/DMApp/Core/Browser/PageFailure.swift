import DMCore
import DMWeb
import Foundation

/// Why a page did not load. The engine keeps the page that was there, so the browser says it in a strip
/// above its controls.
struct PageFailure: Equatable {
    let url: URL
    let message: String
    /// A form is not sent again by itself.
    let canRetry: Bool

    /// `proxied`: what the local proxy knows. Behind it, the engine only sees its connection close.
    init(url: URL, _ failure: WebFailure, proxied: URLError.Code?, method: String) {
        self.url = url
        message = (proxied ?? failure.code).flatMap(Self.reason) ?? failure.message
        canRetry = method.uppercased() == "GET"
    }

    static func reason(_ code: URLError.Code) -> String? {
        switch code {
        case .cannotFindHost, .dnsLookupFailed: return L("Site not found")
        case .cannotConnectToHost: return L("Couldn't connect to this site")
        case .timedOut: return L("The site took too long to respond")
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return L("No internet connection")
        case .networkConnectionLost: return L("The connection was lost")
        case .httpTooManyRedirects, .redirectToNonExistentLocation: return L("The site's redirects don't work")
        case .badServerResponse, .cannotParseResponse, .zeroByteResource: return L("The site's response is invalid")
        case .appTransportSecurityRequiresSecureConnection: return L("This site doesn't use a secure connection")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return L("Couldn't make a secure connection: the site's certificate is invalid or not trusted")
        case .clientCertificateRequired, .clientCertificateRejected: return L("The site asks for a client certificate")
        default: return nil
        }
    }
}
