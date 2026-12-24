import DMCore
import WebKit

extension PageResponse {
    /// What WebKit says of a response, for those the proxy did not see.
    init(_ response: WKNavigationResponse) {
        let http = response.response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (name, value) in http?.allHeaderFields ?? [:] {
            if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
        }
        if headers["content-type"] == nil, let type = response.response.mimeType { headers["content-type"] = type }
        self.init(url: response.response.url, status: http?.statusCode ?? 200, headers: headers,
                  name: headers["content-disposition"].flatMap { RichBrowser.filename($0) }, canShow: response.canShowMIMEType)
    }
}
