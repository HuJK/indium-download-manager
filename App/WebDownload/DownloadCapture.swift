import Foundation
import WebKit
import DMCore

/// WebKit's own answer to whether a response is a download, for what the proxy did not decide
/// (it took a download over before WebKit sees it). The rules are the user's (`DownloadGuess`).
enum DownloadCapture {
    /// True when a response should be downloaded instead of displayed.
    static func isDownload(_ response: WKNavigationResponse, guess: DownloadGuess) -> Bool {
        let http = response.response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (name, value) in http?.allHeaderFields ?? [:] {
            if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
        }
        if headers["content-type"] == nil, let type = response.response.mimeType { headers["content-type"] = type }
        return guess.isDownload(.init(url: response.response.url, headers: headers,
                                      name: headers["content-disposition"].flatMap { RichBrowser.filename($0) },
                                      canShow: response.canShowMIMEType))
    }
}
