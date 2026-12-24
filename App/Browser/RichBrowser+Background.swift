import Foundation
import WebKit
import DMCore
import DMApple
import DMSniff

/// A response the background route gives back to the page (plan section 10, the proxy's two routes): served once
/// by the proxy's `answer` when the page asks for its URL, then deleted. A redirect goes back as a
/// 302 to the last URL, whose response is then served from the file without asking the server again.
enum GivenBack {
    case redirect(URL)
    case file(URL, HTTPURLResponse)
}

/// What the background route came to for one request.
enum BackgroundOutcome {
    /// A task took it, the user sent it to another engine, or cancelled a file no page can show: the page stays.
    case taken
    /// For the page: the response and its whole body (nil when the body did not arrive whole).
    case page(HTTPURLResponse, URL?)
    /// No answer at all.
    case failed(String)
}

extension RichBrowser {
    // MARK: The background route (plan section 10, the proxy's two routes)

    /// Sends a request on the HTTP engine's background session before there is a task: the download
    /// goes on while the new-task window asks the user, and on in the background once it is a task.
    /// `asked`: the user asked for a download (long-press, `<a download>`), so the window opens for
    /// any 2xx answer; otherwise only when it is a file, which the plugin says.
    func backgroundRoute(_ urlRequest: URLRequest, line taskRequest: TaskRequest, source: WebDownloadSource,
                         tab: BrowserTab, asked: Bool) async -> BackgroundOutcome {
        guard let model, let url = urlRequest.url else { return .failed(L("The app is closing")) }
        let download = model.urlEngine.provisional(urlRequest)
        guard let head = await download.head() else {
            return .failed(download.failure?.localizedDescription ?? L("The server didn't respond"))
        }
        func giveBack() async -> BackgroundOutcome {
            await download.end()
            return .page(download.response ?? head, download.failure == nil ? download.takeFile() : nil)
        }
        let final = head.url ?? url
        var headers: [String: String] = [:]
        for (key, value) in head.allHeaderFields {
            if let key = key as? String, let value = value as? String { headers[key.lowercased()] = value }
        }
        let status = head.statusCode
        let response = PageResponse(url: final, status: status, headers: headers, name: Self.filename(headers["content-disposition"]))
        let handling = handling(source)
        guard (200..<300).contains(status), status != 204, handling != .off,
              asked || handling == .event || response.isFile else { return await giveBack() }
        /// Not a download after all.
        func leave() async -> BackgroundOutcome {
            if response.canShow { return await giveBack() }
            // Nothing the page could show: it stays, and the rest is not worth waiting for.
            download.cancel()
            return .taken
        }
        let method = (urlRequest.httpMethod ?? "GET").uppercased()
        let name = FileNames.sanitize(response.name ?? FileNames.name(from: final) ?? final.host ?? "download")
        // The session undoes a content coding itself: the length on the wire is not the file's.
        let size = headers["content-encoding"] == nil && head.expectedContentLength > 0 ? head.expectedContentLength : nil
        let etag = headers["etag"].flatMap { $0.hasPrefix("W/") ? nil : $0 }
        let resumable = method == "GET" && ((headers["accept-ranges"] ?? "").lowercased().contains("bytes") || (etag ?? headers["last-modified"]) != nil)
        let line = EngineOffer(taskRequest, name: name, size: size)
        let held = HeldResponse(.arriving { engine, task, entry in
            // The download is running already (no second request).
            engine.attach(download, taskID: task, entryID: entry)
            return nil
        }, request: taskRequest, name: name, size: size, type: response.type, resumable: resumable,
                                note: asked ? L("Already downloading in the background. Tap \"Cancel\" to open the link in the page.")
                                    : L("Already downloading in the background. Tap \"Cancel\" to give it back to the page."),
                                received: { download.received })
        var isTaken = false
        if handling == .event {
            let answer = await tell(final, line: line, handle: held, response: response, resumable: resumable, asked: asked, source: source,
                                    method: method, from: tab)
            isTaken = answer == .taken
            if answer == .left || (answer == .unanswered && !asked && !response.isFile) { return await leave() }
        }
        if !isTaken {
            let origin = TaskSource(pluginID: plugin.id, originURL: tab.pageURL)
            model.presentNewTask(NewTaskRequest(subject: .request(line, held: held), source: origin))
        }
        switch await held.wait() {
        case .page:
            return await leave()
        case .elsewhere:
            download.cancel()
            return .taken
        case .taken:
            capturedCount += 1
            return .taken
        }
    }

    /// "Download Link" and `<a download>`: the app sends the request itself, with the plugin's cookies. A
    /// background session cannot go through the proxy (it stops when the app is suspended), so the
    /// cookies come from the plugin's store and the proxy's keeper (`cookieJar`). Given back, the page
    /// loads the link and the proxy answers with what arrived.
    func downloadInBackground(_ url: URL, source: WebDownloadSource, from tab: BrowserTab) async {
        guard let model else { return }
        if handling(source) == .off {
            model.showBanner(L("\"\(plugin.manifest.name)\" doesn't download files from pages"))
            return
        }
        let cookies = await model.cookieJar(for: plugin.id).allCookies()
        if userAgent == nil, let webView = tab.webView {
            userAgent = try? await webView.evaluateJavaScript("navigator.userAgent") as? String
        }
        let sent = BrowserRequest.makeRequest(url: url, referer: tab.pageURL, userAgent: userAgent, cookies: cookies)
        var urlRequest = URLRequest(url: url)
        for (name, value) in sent.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        // The task keeps no cookie: it reads the plugin's store each time it requests (plan section 9).
        var taskRequest = BrowserRequest.makeRequest(url: url, referer: tab.pageURL, userAgent: userAgent, cookies: [])
        taskRequest.cookies = TaskRequest.jar
        switch await backgroundRoute(urlRequest, line: taskRequest, source: source, tab: tab, asked: true) {
        case .taken:
            break
        case .failed(let message):
            model.showBanner(L("Download failed: \(message)"))
        case .page(let response, let file):
            let final = response.url ?? url
            tab.giveBack(final)
            if let file {
                if model.webProxy.isProxied(plugin.id) {
                    if BackgroundRoutes.key(final.absoluteString) != BackgroundRoutes.key(url.absoluteString) {
                        stash(.redirect(final), for: url)
                    }
                    stash(.file(file, response), for: final)
                } else {
                    // No proxy to answer with it: the page asks the server again.
                    try? FileManager.default.removeItem(at: file)
                }
            }
            tab.load(url)
        }
    }

    /// The proxy asks (`WebProxyHandler.answer`): a URL with a response to give back, or a navigation
    /// that took the plugin's switch (`route`).
    func answer(_ request: WebProxyRequest, route: Bool) async -> WebProxyAnswer? {
        guard let url = URL(string: request.url) else { return nil }
        if let given = takeGivenBack(url) { return Self.answer(given) }
        guard route, let tab = tab(for: request) else { return nil }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method.uppercased()
        let hop: Set<String> = ["host", "connection", "keep-alive", "proxy-connection", "proxy-authorization", "te", "upgrade",
                                "content-length", "transfer-encoding", "expect", "accept-encoding"]
        for field in request.fields where !hop.contains(field.name.lowercased()) {
            urlRequest.addValue(field.value, forHTTPHeaderField: field.name)
        }
        urlRequest.httpBody = request.body
        var taskRequest = TaskRequest(url: url, method: request.method.uppercased(), headers: Self.reusableHeaders(request.fields),
                                      cookies: TaskRequest.jar)
        if let body = request.body { taskRequest.body = String(data: body, encoding: .utf8) }
        switch await backgroundRoute(urlRequest, line: taskRequest, source: .page, tab: tab, asked: false) {
        case .taken:
            tab.takenAway[url] = Date()
            return Self.takenAnswer
        case .failed(let message):
            // Not sent again on the proxy's own connection: a form may have reached the server.
            return Self.textAnswer(502, L("Background download failed: \(message)"))
        case .page(let response, let file):
            let final = response.url ?? url
            tab.giveBack(final)
            guard let file else { return Self.textAnswer(502, L("The background download didn't finish")) }
            if BackgroundRoutes.key(final.absoluteString) != BackgroundRoutes.key(url.absoluteString) {
                stash(.file(file, response), for: final)
                return Self.answer(.redirect(final))
            }
            return Self.answer(.file(file, response))
        }
    }

    // MARK: Given back

    /// Kept for a few minutes: a page that never asks for it does not keep the file.
    static let givenBackLifetime: TimeInterval = 300

    func stash(_ given: GivenBack, for url: URL) {
        let key = BackgroundRoutes.key(url.absoluteString)
        dropExpiredGivenBack()
        if let old = givenBack[key] { Self.discard(old.given) }
        givenBack[key] = (given, Date().addingTimeInterval(Self.givenBackLifetime))
        model?.webProxy.routes.stash(model?.webProxy.uid(for: plugin.id) ?? 0, key)
    }

    private func takeGivenBack(_ url: URL) -> GivenBack? {
        let key = BackgroundRoutes.key(url.absoluteString)
        model?.webProxy.routes.unstash(model?.webProxy.uid(for: plugin.id) ?? 0, key)
        dropExpiredGivenBack()
        return givenBack.removeValue(forKey: key)?.given
    }

    private func dropExpiredGivenBack() {
        let now = Date()
        for (key, item) in givenBack where item.until < now {
            givenBack[key] = nil
            Self.discard(item.given)
            model?.webProxy.routes.unstash(model?.webProxy.uid(for: plugin.id) ?? 0, key)
        }
    }

    private static func discard(_ given: GivenBack) {
        if case .file(let file, _) = given { try? FileManager.default.removeItem(at: file) }
    }

    /// The page sees what the server answered, without its cookies (the background session's
    /// `Set-Cookie`s are lost, plan section 10) and without the coding the session undid.
    private static func answer(_ given: GivenBack) -> WebProxyAnswer {
        switch given {
        case .redirect(let url):
            return WebProxyAnswer(status: 302, fields: [.init("Location", url.absoluteString), .init("Cache-Control", "no-store")],
                                  body: AsyncThrowingStream { $0.finish() })
        case .file(let file, let response):
            let dropped: Set<String> = ["content-encoding", "content-length", "transfer-encoding", "connection", "keep-alive",
                                        "set-cookie", "set-cookie2", "strict-transport-security", "alt-svc"]
            var fields: [WebProxyHead.Field] = []
            for (key, value) in response.allHeaderFields {
                guard let name = key as? String, let value = value as? String, !dropped.contains(name.lowercased()) else { continue }
                fields.append(.init(name, value))
            }
            let body = AsyncThrowingStream<Data, any Error> { continuation in
                let reader = Task.detached {
                    defer { try? FileManager.default.removeItem(at: file) }
                    do {
                        let handle = try FileHandle(forReadingFrom: file)
                        defer { try? handle.close() }
                        while !Task.isCancelled, let chunk = try handle.read(upToCount: 64 << 10), !chunk.isEmpty {
                            continuation.yield(chunk)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in reader.cancel() }
            }
            return WebProxyAnswer(status: response.statusCode, fields: fields, body: body)
        }
    }

    /// Taken into a task: the page's navigation sees the marker and stays (as with the usual take).
    private static var takenAnswer: WebProxyAnswer {
        WebProxyAnswer(status: 200, fields: [.init(webProxyTakenField, "1"), .init("Content-Type", "application/octet-stream")],
                       body: AsyncThrowingStream { $0.finish(throwing: URLError(.cancelled)) })
    }

    private static func textAnswer(_ status: Int, _ text: String) -> WebProxyAnswer {
        WebProxyAnswer(status: status, fields: [.init("Content-Type", "text/plain; charset=utf-8")],
                       body: AsyncThrowingStream { $0.yield(Data(text.utf8)); $0.finish() })
    }
}
