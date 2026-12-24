import DMCore
import Foundation
import SwiftUI

/// Why a page did not load. WebKit keeps the page that was there, so the browser says it in a strip
/// above its controls.
struct PageFailure: Equatable {
    let url: URL
    let message: String
    /// A form is not sent again by itself.
    let canRetry: Bool

    /// `proxied`: what the local proxy knows. Behind it, WebKit only sees its connection close.
    init(url: URL, error: Error, proxied: URLError.Code?, method: String) {
        self.url = url
        let error = error as NSError
        let code = proxied ?? (error.domain == NSURLErrorDomain ? URLError.Code(rawValue: error.code) : nil)
        message = code.flatMap(Self.reason) ?? error.localizedDescription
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

struct PageFailureStrip: View {
    let failure: PageFailure
    let retry: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Couldn't open \(failure.url.host ?? failure.url.absoluteString)").font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(failure.message).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if failure.canRetry { Button("Try Again", action: retry).font(.subheadline) }
            Button(action: close) { Image(systemName: "xmark").font(.footnote) }
                .foregroundStyle(.secondary)
                .accessibilityLabel("Close")
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .accessibilityElement(children: .contain)
    }
}
