import Foundation
import SwiftUI

/// Why a page did not load. WebKit keeps the page that was there, so the browser says it in a strip
/// under the address bar.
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
        case .cannotFindHost, .dnsLookupFailed: return "找不到這個網站"
        case .cannotConnectToHost: return "連不上這個網站"
        case .timedOut: return "網站太久沒有回應"
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return "沒有網路連線"
        case .networkConnectionLost: return "連線中斷了"
        case .httpTooManyRedirects, .redirectToNonExistentLocation: return "網站的轉址有問題"
        case .badServerResponse, .cannotParseResponse, .zeroByteResource: return "網站的回應無效"
        case .appTransportSecurityRequiresSecureConnection: return "這個網站沒有使用安全連線"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return "沒辦法建立安全連線：網站的憑證無效或不受信任"
        case .clientCertificateRequired, .clientCertificateRejected: return "網站要求用戶端憑證"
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
                Text("打不開 \(failure.url.host ?? failure.url.absoluteString)").font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(failure.message).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if failure.canRetry { Button("重試", action: retry).font(.subheadline) }
            Button(action: close) { Image(systemName: "xmark").font(.footnote) }
                .foregroundStyle(.secondary)
                .accessibilityLabel("關閉")
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
        .accessibilityElement(children: .contain)
    }
}
