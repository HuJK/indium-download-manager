import DMCore
import Foundation
import DMWeb

extension PageResponse {
    /// What the web engine says of a response, for those the proxy did not see.
    init(_ response: WebResponse) {
        var headers = response.headers
        if headers["content-type"] == nil, let type = response.type { headers["content-type"] = type }
        self.init(url: response.url, status: response.status, headers: headers,
                  name: headers["content-disposition"].flatMap { RichBrowser.filename($0) }, canShow: response.canShow)
    }
}
