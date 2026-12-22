import Foundation
import WebKit
import DMCore
import DMApple
import DMSniff

/// A response the background route gives back to the page (plan section 10, 代理的兩條路): served once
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
    // MARK: The background route (plan section 10, 代理的兩條路)

    /// Sends a request on the HTTP engine's background session before there is a task: the download
    /// goes on while the new-task window asks the user, and on in the background once it is a task.
    /// `asked`: the user asked for a download (long-press, `<a download>`), so the window opens for
    /// any 2xx answer; otherwise only when the download guess says it is one.
    func backgroundRoute(_ urlRequest: URLRequest, line taskRequest: TaskRequest, source: WebDownloadSource,
                         tab: BrowserTab, asked: Bool) async -> BackgroundOutcome {
        guard let model, let url = urlRequest.url else { return .failed("app 正在結束") }
        let download = model.urlEngine.provisional(urlRequest)
        guard let head = await download.head() else {
            return .failed(download.failure?.localizedDescription ?? "伺服器沒有回應")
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
        let named = Self.filename(headers["content-disposition"])
        let guess = model.downloadGuess
        guard (200..<300).contains(status), status != 204,
              asked || guess.isDownload(.init(url: final, headers: headers, name: named)) else { return await giveBack() }
        var handling = handling(source)
        if handling == .off { return await giveBack() }
        let method = (urlRequest.httpMethod ?? "GET").uppercased()
        let name = FileNames.sanitize(named ?? FileNames.name(from: final) ?? final.host ?? "download")
        // The session undoes a content coding itself: the length on the wire is not the file's.
        let size = headers["content-encoding"] == nil && head.expectedContentLength > 0 ? head.expectedContentLength : nil
        let type = headers["content-type"]?.split(separator: ";").first.map(String.init)
        let etag = headers["etag"].flatMap { $0.hasPrefix("W/") ? nil : $0 }
        let resumable = method == "GET" && ((headers["accept-ranges"] ?? "").lowercased().contains("bytes") || (etag ?? headers["last-modified"]) != nil)
        let line = NewTaskLine(taskRequest, name: name, size: size)
        if handling == .event {
            switch await askAboutDownload(final, line: line, source: source, method: method, from: tab, head: (status, type, resumable)) {
            case nil:
                // The plugin proposed the request itself (its own window asks).
                download.cancel()
                return .taken
            case .off?:
                return await giveBack()
            case let other?:
                handling = other
            }
        }
        let held = HeldResponse(line: final.absoluteString, method: method, name: name, size: size, type: type,
                                resumable: resumable,
                                note: asked ? "已經在背景下載。按「下載」加入下載列表，App 進背景也會繼續；按「取消」在網頁打開這個連結，網頁顯示不了的就不下載。"
                                    : "已經在背景下載。按「下載」加入下載列表，App 進背景也會繼續；不是要下載的話按「取消」，交回網頁：網頁顯示得了的就直接顯示。")
        let origin = TaskSource(pluginID: plugin.id, originURL: tab.pageURL)
        model.presentNewTask(NewTaskRequest(text: final.absoluteString, prepared: [final.absoluteString: line],
                                            source: origin, held: held))
        switch await held.wait() {
        case .page:
            // Nothing the page could show: it stays, and the rest is not worth waiting for.
            if let type, !DownloadGuess.displayable(type.lowercased()) {
                download.cancel()
                return .taken
            }
            return await giveBack()
        case .elsewhere:
            download.cancel()
            return .taken
        case .take(let placement):
            var entry = TaskEntry(name: name, request: taskRequest, expectedBytes: size)
            entry.state = .downloading
            var task = DownloadTask(title: name, kind: .file, engine: .http, source: origin, entries: [entry],
                                    descriptor: TaskDescriptor(engine: EngineRef.http.id, name: name, requests: [.request(taskRequest)]))
            task.directory = placement.cleanDirectory
            task.place(name: placement.cleanName, title: placement.cleanTitle)
            // Not through the coordinator: the download is running already (no second request).
            model.store.add(task)
            model.urlEngine.attach(download, taskID: task.id, entryID: entry.id)
            tab.userDownloads.remove(url)
            capturedCount += 1
            model.showBanner("已加入下載：\(task.title)")
            return .taken
        }
    }

    /// 「下載連結」 and `<a download>`: the app sends the request itself, with the plugin's cookies. A
    /// background session cannot go through the proxy (it stops when the app is suspended), so the
    /// cookies come from the plugin's store and the proxy's keeper (`cookieJar`). Given back, the page
    /// loads the link and the proxy answers with what arrived.
    func downloadInBackground(_ url: URL, source: WebDownloadSource, from tab: BrowserTab) async {
        guard let model else { return }
        if handling(source) == .off {
            model.showBanner("「\(plugin.manifest.name)」不下載網頁裡的檔案")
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
            model.showBanner("下載失敗：\(message)")
        case .page(let response, let file):
            let final = response.url ?? url
            tab.returnedToPage.insert(final)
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
        let source: WebDownloadSource = tabs.contains { $0.userDownloads.contains(url) } ? .user : .page
        switch await backgroundRoute(urlRequest, line: taskRequest, source: source, tab: tab, asked: false) {
        case .taken:
            tab.takenAway[url] = Date()
            return Self.takenAnswer
        case .failed(let message):
            // Not sent again on the proxy's own connection: a form may have reached the server.
            return Self.textAnswer(502, "背景下載失敗：\(message)")
        case .page(let response, let file):
            let final = response.url ?? url
            tab.returnedToPage.insert(final)
            guard let file else { return Self.textAnswer(502, "背景下載沒有收完") }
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
