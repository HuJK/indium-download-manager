import Foundation

/// One request that is turned into a download once its response head is in, the way a proxy
/// would divert it, and optionally handed to another session part way through. With `direct` it
/// is a download task of that kind of session from the start instead.
final class Flow: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    enum Target: String, Sendable { case foreground, background }

    struct Outcome: Codable, Sendable {
        var status = 0
        var becameDownload = false
        var fileBytes = 0
        var fileCorrect = false
        var error: String?
        /// Hand-over only.
        var interruptedAtBytes: Int?
        var resumeDataBytes: Int?
        var handedTo: String?
        var resumedAtOffset: Int64?
    }

    private let request: URLRequest
    private let expected: Data
    private let handOver: Target?
    private let direct: Target?
    private let lock = NSLock()
    private var outcome = Outcome()
    private var headSeen = false
    private var done = false
    private var handingOver = false
    private var first: URLSession!
    private var second: URLSession?

    init(url: URL, method: String = "GET", body: Data? = nil, expected: Data, handOver: Target? = nil,
         direct: Target? = nil) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type") }
        self.request = request
        self.expected = expected
        self.handOver = handOver
        self.direct = direct
        super.init()
    }

    func start() {
        if let direct {
            first = URLSession(configuration: Self.configuration(direct), delegate: self, delegateQueue: nil)
            first.downloadTask(with: request).resume()
            return
        }
        // The same settings as the proxy's own session.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        first = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        first.dataTask(with: request).resume()
    }

    static func configuration(_ target: Target) -> URLSessionConfiguration {
        switch target {
        case .foreground:
            return .ephemeral
        case .background:
            let configuration = URLSessionConfiguration.background(withIdentifier: "probe.flow.\(UUID().uuidString)")
            configuration.isDiscretionary = false
            configuration.sessionSendsLaunchEvents = false
            return configuration
        }
    }

    /// True once the response head is in and the task is becoming a download.
    func waitHead(seconds: Double = 15) async -> Bool {
        await wait(seconds) { self.headSeen || self.done }
        return lock.withLock { headSeen }
    }

    func waitDone(seconds: Double = 40) async -> Outcome {
        await wait(seconds) { self.done }
        let result: Outcome = lock.withLock {
            if !done, outcome.error == nil { outcome.error = "timed out" }
            return outcome
        }
        first.invalidateAndCancel()
        second?.invalidateAndCancel()
        return result
    }

    private func wait(_ seconds: Double, until ready: @escaping () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if lock.withLock(ready) { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func finish(_ change: (inout Outcome) -> Void) {
        lock.withLock {
            change(&outcome)
            done = true
        }
    }

    // MARK: delegates

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        lock.withLock {
            outcome.status = (response as? HTTPURLResponse)?.statusCode ?? 0
            headSeen = true
        }
        // The decision point: the same response goes on into a file.
        completionHandler(.becomeDownload)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didBecome downloadTask: URLSessionDownloadTask) {
        lock.withLock { outcome.becameDownload = true }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let handOver, session === first, totalBytesWritten * 10 > Int64(expected.count) * 3 else { return }
        let begin: Bool = lock.withLock {
            if handingOver { return false }
            handingOver = true
            outcome.interruptedAtBytes = Int(totalBytesWritten)
            return true
        }
        guard begin else { return }
        downloadTask.cancel { [self] resumeData in
            guard let resumeData else {
                return finish { $0.error = "the interrupted download gave no resume data" }
            }
            let next = URLSession(configuration: Self.configuration(handOver), delegate: self, delegateQueue: nil)
            lock.withLock {
                outcome.resumeDataBytes = resumeData.count
                outcome.handedTo = handOver.rawValue
                second = next
            }
            next.downloadTask(withResumeData: resumeData).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64,
                    expectedTotalBytes: Int64) {
        lock.withLock { outcome.resumedAtOffset = fileOffset }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let data = (try? Data(contentsOf: location)) ?? Data()
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode
        lock.withLock {
            if outcome.status == 0, let status { outcome.status = status }
            outcome.fileBytes = data.count
            outcome.fileCorrect = data == expected
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            // The first session's task ends as cancelled when it is handed over.
            if session === first, lock.withLock({ handingOver }) { return }
            finish { $0.error = "\((error as NSError).domain) \((error as NSError).code): \(error.localizedDescription)" }
        } else {
            finish { _ in }
        }
    }
}

/// The other way to keep a response: the request stays a data task and the app writes the bytes
/// itself, so the part it has is its own. The rest comes from a background download task with a
/// Range of the app's making, and the two are joined.
final class Splice: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private let url: URL
    private let expected: Data
    private let lock = NSLock()
    private var outcome = Flow.Outcome()
    private var part = Data()
    private var interrupting = false
    private var done = false
    private var first: URLSession!
    private var second: URLSession?

    init(url: URL, expected: Data) {
        self.url = url
        self.expected = expected
        super.init()
    }

    func start() {
        first = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        first.dataTask(with: url).resume()
    }

    func waitDone(seconds: Double = 40) async -> Flow.Outcome {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !lock.withLock({ done }) {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let result: Flow.Outcome = lock.withLock {
            if !done, outcome.error == nil { outcome.error = "timed out" }
            return outcome
        }
        first.invalidateAndCancel()
        second?.invalidateAndCancel()
        return result
    }

    private func finish(_ error: String? = nil) {
        lock.withLock {
            if let error { outcome.error = error }
            done = true
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let interrupt: Bool = lock.withLock {
            part.append(data)
            guard !interrupting, part.count * 10 > expected.count * 3 else { return false }
            interrupting = true
            return true
        }
        if interrupt { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard session === first else {
            return finish(error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" })
        }
        let (have, interrupted) = lock.withLock { (part.count, interrupting) }
        guard interrupted else { return finish("the first request ended before it was interrupted") }
        var request = URLRequest(url: url)
        request.setValue("bytes=\(have)-", forHTTPHeaderField: "Range")
        request.setValue("\"probe-1\"", forHTTPHeaderField: "If-Range")
        let next = URLSession(configuration: Flow.configuration(.background), delegate: self, delegateQueue: nil)
        lock.withLock {
            outcome.interruptedAtBytes = have
            outcome.handedTo = "background, with a Range of the app's own"
            second = next
        }
        next.downloadTask(with: request).resume()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let rest = (try? Data(contentsOf: location)) ?? Data()
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        lock.withLock {
            // The status of the second request: 206 when the server kept to the Range.
            outcome.status = status
            outcome.resumedAtOffset = Int64(part.count)
            outcome.fileBytes = part.count + rest.count
            outcome.fileCorrect = part + rest == expected
        }
    }
}
