import Foundation
import WebKit
import DMCore
import DMApple
import DMRuntime
import DMSniff

/// A response the proxy holds while the new-task window asks the user (plan section 10, 代理接手):
/// none of its body has moved yet, so it can still go to the page.
@MainActor
final class HeldResponse {
    enum Choice {
        /// Taken over: the body goes into a task, named and placed as the user set it; the page stays.
        case take(TaskPlacement)
        /// The user picked another engine, which requests the file again: dropped, the page stays.
        case elsewhere
        /// Not a download after all: the page gets the response as if nothing happened.
        case page
    }

    /// The URL, as the window's line.
    let line: String
    let method: String
    let name: String
    let size: Int64?
    let type: String?
    let resumable: Bool
    /// Another engine may request it again (a GET); a form's POST, or a file only the page makes
    /// (`blob:`, `data:`, a script's bytes), can only be taken as it is.
    let replayable: Bool
    /// What the window says about it besides its name and size; nil: the usual.
    let note: String?
    /// False when `name` is only a stand-in: the page names the file once it makes it.
    let knowsName: Bool
    /// Nothing the page received, but the page itself: MSE 錄製.
    let recording: Bool

    private var answer: CheckedContinuation<Choice, Never>?
    private var decided: Choice?

    init(line: String, method: String, name: String, size: Int64?, type: String?, resumable: Bool,
         replayable: Bool? = nil, note: String? = nil, knowsName: Bool = true, recording: Bool = false) {
        self.recording = recording
        self.line = line
        self.method = method
        self.name = name
        self.size = size
        self.type = type
        self.resumable = resumable
        self.replayable = replayable ?? (method == "GET")
        self.note = note
        self.knowsName = knowsName
    }

    func wait() async -> Choice {
        if let decided { return decided }
        return await withCheckedContinuation { answer = $0 }
    }

    /// The first answer counts (the window closing afterwards says `page` again).
    func decide(_ choice: Choice) {
        guard decided == nil else { return }
        decided = choice
        answer?.resume(returning: choice)
        answer = nil
    }
}

/// A held response the user sent to another engine: stopped at once, nothing is saved.
final class DroppedResponse: WebProxySink, @unchecked Sendable {
    func begin(cancel: @escaping @Sendable () -> Void) { cancel() }
    func receive(_ data: Data) {}
    func finish(_ error: (any Error)?) {}
}

/// A request the proxy saw that carries media (plan section 10, 嗅探): what the `sniff` event and
/// `tab.requests()` give the plugin, and what a proposal with its code downloads.
struct SniffedRequest {
    let ref: String
    let media: String
    let url: URL
    let type: String?
    let size: Int64?
    let request: TaskRequest
    let at: Date

    var value: JSHostValue {
        var response: [String: JSHostValue] = [:]
        if let type { response["type"] = .string(type) }
        if let size { response["size"] = .number(Double(size)) }
        return .object(["ref": .string(ref), "kind": .string("sniffed"), "media": .string(media), "content": .string("http"),
                        "url": .string(url.absoluteString), "method": .string("GET"),
                        "headers": .object(request.headers["Referer"].map { ["Referer": .string($0)] } ?? [:]),
                        "response": .object(response),
                        "can": .object(["reissue": .bool(true), "resume": .bool(true), "background": .bool(true)])])
    }
}

extension RichBrowser {
    // MARK: Responses through the proxy

    /// Every response of this plugin's pages that came from the network: sniffed when it carries
    /// media the plugin asked for; taken over when it is a download (plan section 10). A download
    /// to confirm waits here, its body held by the proxy, until the user answers.
    func proxied(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
        guard let url = URL(string: request.url), (200..<300).contains(status) else { return .pass }
        var headers: [String: String] = [:]
        for field in fields where headers[field.name.lowercased()] == nil { headers[field.name.lowercased()] = field.value }
        let tab = tab(for: request)
        if !(web.sniff ?? []).isEmpty, let tab { sniff(url, request: request, headers: headers, tab: tab) }
        let source: WebDownloadSource = tabs.contains { $0.userDownloads.contains(url) } ? .user : .page
        // Pages fetch files for themselves (a PDF viewer): only navigations, or what the user asked for.
        let guess = model?.downloadGuess ?? DownloadGuess()
        guard request.navigation || source == .user, status != 204, status != 206,
              guess.isDownload(.init(url: url, headers: headers, name: Self.filename(headers["content-disposition"]))),
              let tab else { return .pass }
        let decision = await takeOver(url, request: request, status: status, headers: headers, source: source, tab: tab)
        if case .take = decision { tab.takenAway[url] = Date() }
        return decision
    }

    /// Which tab sent a request: a navigation goes to the tab loading that URL; anything else to the
    /// tab whose page is the referrer (or its origin, which is all a cross-origin referrer carries).
    /// The proxy only knows the plugin, so this is a guess; the active tab when nothing matches.
    func tab(for request: WebProxyRequest) -> BrowserTab? {
        let url = URL(string: request.url)
        if request.document, let tab = tabs.first(where: { $0.requestedURL == url || $0.pageURL == url }) { return tab }
        if let referrer = request.referrer.flatMap(URL.init(string:)) {
            if let tab = tabs.first(where: { $0.pageURL == referrer }) { return tab }
            let origin = Self.origin(referrer)
            // A page that moved into a task is no tab's.
            if handedOver.contains(where: { $0.tab?.pageURL.map(Self.origin) == origin }) { return nil }
            if let active, active.pageURL.map(Self.origin) == origin { return active }
            if let tab = tabs.first(where: { $0.pageURL.map(Self.origin) == origin }) { return tab }
        }
        return active
    }

    private static func origin(_ url: URL) -> String {
        "\(url.scheme ?? "")://\(url.host ?? "")\(url.port.map { ":\($0)" } ?? "")"
    }

    /// The headers worth sending again: what the page sent, without its login (cookies come from the
    /// plugin's store when the request is made, plan section 9) and without the proxy's own.
    static func reusableHeaders(_ fields: [WebProxyHead.Field]) -> [String: String] {
        let dropped: Set<String> = ["cookie", "authorization", "proxy-authorization", "proxy-connection", "host",
                                    "content-length", "connection", "keep-alive", "te", "upgrade", "range", "if-range",
                                    "accept-encoding", "transfer-encoding", "expect"]
        var headers: [String: String] = [:]
        for field in fields where !dropped.contains(field.name.lowercased()) && !field.name.lowercased().hasPrefix("sec-") {
            headers[field.name] = field.value
        }
        return headers
    }

    // MARK: Taking a download over (plan section 10, 代理接手)

    private func fields(_ headers: [String: String]) -> [WebProxyHead.Field] {
        headers.map { WebProxyHead.Field($0.key, $0.value) }
    }

    private func takeOver(_ url: URL, request: WebProxyRequest, status: Int, headers: [String: String],
                          source: WebDownloadSource, tab: BrowserTab) async -> WebProxyDecision {
        let handling = handling(source)
        guard handling != .off, let model else { return .pass }
        // The proxy hands a taken body on decoded; one in a coding it can't undo stays with the page.
        guard WebProxyContentCoding.canDecode(fields(headers)) else { return .pass }
        let encoded = !WebProxyContentCoding.codings(fields(headers)).isEmpty
        let name = FileNames.sanitize(Self.filename(headers["content-disposition"]) ?? FileNames.name(from: url) ?? url.host ?? "download")
        let size = encoded ? nil : headers["content-length"].flatMap { Int64($0) }
        let etag = headers["etag"].flatMap { $0.hasPrefix("W/") ? nil : $0 }
        let validator = etag ?? headers["last-modified"]
        let resumable = request.method.uppercased() == "GET" && !encoded
            && ((headers["accept-ranges"] ?? "").lowercased().contains("bytes") || validator != nil)
        let taskRequest = TaskRequest(url: url, method: request.method.uppercased(), headers: Self.reusableHeaders(request.fields),
                                      cookies: TaskRequest.jar)
        let origin = TaskSource(pluginID: plugin.id, originURL: tab.pageURL)
        let line = NewTaskLine(taskRequest, name: name, size: size)
        let type = headers["content-type"]?.split(separator: ";").first.map(String.init)
        if handling == .event {
            // The operation logic decides first; the proxy holds the response meanwhile (nothing of it moves).
            switch await askAboutDownload(url, line: line, source: source, method: request.method.uppercased(), from: tab,
                                          head: (status, type, resumable)) {
            case nil:
                // The plugin proposed the request itself (its own window asks): the page stays.
                tab.userDownloads.remove(url)
                return .take(DroppedResponse())
            case .off?:
                tab.returnedToPage.insert(url)
                return .pass
            default:
                break
            }
        }
        // Asked first, taken after (plan section 7, 新任務一律經過使用者): the proxy holds the response
        // while the new-task window is up, so 「取消」 can still give it to the page.
        let placement: TaskPlacement
        let held = HeldResponse(line: url.absoluteString, method: request.method.uppercased(), name: name, size: size,
                                type: type, resumable: resumable)
        model.presentNewTask(NewTaskRequest(text: url.absoluteString, prepared: [url.absoluteString: line],
                                            source: origin, held: held))
        switch await held.wait() {
        case .page:
            tab.returnedToPage.insert(url)
            return .pass
        case .elsewhere:
            tab.userDownloads.remove(url)
            return .take(DroppedResponse())
        case .take(let chosen):
            placement = chosen
        }
        var entry = TaskEntry(name: name, request: taskRequest, expectedBytes: size)
        entry.state = .downloading
        var task = DownloadTask(title: name, kind: .file, engine: .http, source: origin, entries: [entry],
                                descriptor: TaskDescriptor(engine: EngineRef.http.id, name: name, requests: [.request(taskRequest)]))
        task.directory = placement.cleanDirectory
        task.place(name: placement.cleanName, title: placement.cleanTitle)
        model.store.add(task)
        let transfer: AdoptedTransfer
        do {
            transfer = try model.urlEngine.adopt(taskID: task.id, entryID: entry.id, resumable: resumable, validator: validator)
        } catch {
            model.store.remove(task.id)
            model.showBanner("沒有接手這個下載：\(error.localizedDescription)")
            return .pass
        }
        tab.userDownloads.remove(url)
        capturedCount += 1
        model.showBanner("已加入下載：\(task.title)")
        return .take(ProxyDownloadSink(transfer))
    }


    /// `attachment; filename="a b.zip"` or `filename*=UTF-8''a%20b.zip`.
    nonisolated static func filename(_ disposition: String?) -> String? {
        guard let disposition else { return nil }
        var plain: String?
        for part in disposition.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            let key = pair[0].lowercased()
            var value = pair[1]
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
            if key == "filename*" {
                let pieces = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                if let encoded = pieces.last, let decoded = String(encoded).removingPercentEncoding, !decoded.isEmpty { return decoded }
            } else if key == "filename", !value.isEmpty {
                // Servers often send UTF-8 bytes as Latin-1.
                plain = value.data(using: .isoLatin1).flatMap { String(data: $0, encoding: .utf8) } ?? value
            }
        }
        return plain
    }

    // MARK: Sniffing (plan section 10, 嗅探)

    /// The media kind of a response: HLS and DASH by type or extension, video and audio files by
    /// type (segments of a stream are left out: the stream is what matters).
    nonisolated static func media(_ url: URL, type: String?) -> String? {
        let type = type?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let ext = url.pathExtension.lowercased()
        if ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(type) || ext == "m3u8" {
            return "hls"
        }
        if type == "application/dash+xml" || ext == "mpd" { return "dash" }
        let segment = ["ts", "m4s", "m4f", "cmfv", "cmfa", "aac"].contains(ext) || type == "video/mp2t" || type.hasSuffix("iso.segment")
        if segment { return nil }
        if type.hasPrefix("video/") || ["mp4", "m4v", "mov", "webm", "mkv"].contains(ext) { return "video" }
        if type.hasPrefix("audio/") || ["mp3", "m4a", "flac", "wav", "ogg", "opus"].contains(ext) { return "audio" }
        return nil
    }

    /// Playlists under another name and type (`text/plain`, `.txt`, an image's name): told by how they begin.
    nonisolated static func playlist(_ beginning: Data) -> String? {
        var text = Substring(String(decoding: beginning, as: UTF8.self))
        if text.hasPrefix("\u{FEFF}") { text = text.dropFirst() }
        text = text.drop(while: \.isWhitespace)
        if text.hasPrefix("#EXTM3U") { return "hls" }
        return text.hasPrefix("<") && text.contains(/<(?:\w+:)?MPD[\s>]/) ? "dash" : nil
    }

    /// Whether how a response begins could say more than its head did.
    var looksAtBeginnings: Bool { web.sniffs("hls") || web.sniffs("dash") }

    /// A response the page got, seen from its first bytes (the proxy asks for GETs only).
    func began(_ request: WebProxyRequest, headers: [String: String], with bytes: Data) {
        guard let media = Self.playlist(bytes), let url = URL(string: request.url), let tab = tab(for: request) else { return }
        note(media, url, request: request, headers: headers, tab: tab)
    }

    private func sniff(_ url: URL, request: WebProxyRequest, headers: [String: String], tab: BrowserTab) {
        guard request.method.uppercased() == "GET", let media = Self.media(url, type: headers["content-type"]) else { return }
        note(media, url, request: request, headers: headers, tab: tab)
    }

    private func note(_ media: String, _ url: URL, request: WebProxyRequest, headers: [String: String], tab: BrowserTab) {
        guard web.sniffs(media) else { return }
        var list = sniffed[tab.id] ?? []
        // A player asks for the same file in ranges: one entry per URL and page.
        list.removeAll { $0.url == url && $0.at < tab.pageSince }
        guard !list.contains(where: { $0.url == url }) else { return }
        var reissued = Self.reusableHeaders(request.fields)
        if reissued["Referer"] == nil, let page = tab.pageURL { reissued["Referer"] = page.absoluteString }
        let total = headers["content-range"].flatMap { $0.split(separator: "/").last }.flatMap { Int64($0) }
        let item = SniffedRequest(ref: "s_" + UUID().uuidString.prefix(8).lowercased(), media: media, url: url,
                                  type: headers["content-type"], size: total ?? headers["content-length"].flatMap { Int64($0) },
                                  request: TaskRequest(url: url, headers: reissued, cookies: TaskRequest.jar), at: Date())
        list.append(item)
        if list.count > Self.sniffedPerTab { list.removeFirst(list.count - Self.sniffedPerTab) }
        sniffed[tab.id] = list
        guard hasOperationLogic else { return }
        var payload: [String: JSHostValue] = [:]
        if case .object(let object) = item.value { payload = object }
        payload["tab"] = info(tab)
        payload["from"] = .object(["page": .string(tab.id.uuidString), "url": tab.pageURL.map { .string($0.absoluteString) } ?? .null])
        send("sniff", payload)
    }

    static let sniffedPerTab = 100

    /// What was found on the page a tab shows now. What earlier pages had keeps its code until the tab closes.
    func sniffedHere(_ tab: BrowserTab) -> [SniffedRequest] { (sniffed[tab.id] ?? []).filter { $0.at >= tab.pageSince } }

    /// A sniffed request by its code: it can be proposed again and again until its tab closes.
    func sniffedRequest(_ ref: String) -> PluginRequestRef? {
        for (tab, list) in sniffed {
            if let item = list.first(where: { $0.ref == ref }) {
                let stream = item.media == "hls" || item.media == "dash"
                // A stream's playlist need not look like one: the address alone would make it a plain file.
                let title = tabs.first { $0.id == tab }?.title ?? ""
                return PluginRequestRef(request: item.request, name: !stream ? FileNames.name(from: item.url)
                                            : title.isEmpty ? nil : FileNames.sanitize(title, fallback: "video") + ".mp4",
                                        size: stream ? nil : item.size, engine: stream ? EngineRef.hls.id : nil)
            }
        }
        return nil
    }
}
