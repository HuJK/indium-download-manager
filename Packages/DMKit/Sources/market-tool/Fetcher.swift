import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Plain HTTP GET for `market-tool userscript`: no cookies, no cache, a size limit.
enum Fetcher {
    struct Failure: Error, LocalizedError {
        var errorDescription: String?
    }

    static func fetch(_ url: URL, limit: Int) throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpShouldHandleCookies = false
        request.setValue("indium-market-tool", forHTTPHeaderField: "User-Agent")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        final class Box: @unchecked Sendable {
            var data: Data?
            var response: URLResponse?
            var error: Error?
        }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, response, error in
            box.data = data
            box.response = response
            box.error = error
            done.signal()
        }.resume()
        done.wait()
        if let error = box.error { throw Failure(errorDescription: "\(url.absoluteString): \(error.localizedDescription)") }
        guard let http = box.response as? HTTPURLResponse else { throw Failure(errorDescription: "\(url.absoluteString): no response") }
        guard http.statusCode == 200 else { throw Failure(errorDescription: "\(url.absoluteString): HTTP \(http.statusCode)") }
        let data = box.data ?? Data()
        guard data.count <= limit else { throw Failure(errorDescription: "\(url.absoluteString) is larger than \(limit) bytes") }
        return data
    }
}
