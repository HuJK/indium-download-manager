import Foundation
import WebKit
import DMCore
import DMApple
import DMRuntime
import DMSniff

/// What a page wants downloaded, held while the new-task window asks the user: as a create-task request's
/// parameter that cannot be written down (`TaskHandle`). It can still go back to the page.
@MainActor
final class HeldResponse: TaskHandle {
    /// What there is of it.
    enum Content {
        /// An answer the proxy, or the background session, has begun to receive. Gives it to the HTTP
        /// engine's entry; the proxy gets where to send the body.
        case arriving(@MainActor (URLSessionEngine, _ taskID: UUID, _ entryID: UUID) throws -> (any WebProxySink)?)
        /// Only the page can make it (`blob:`, a form's answer): WebKit downloads it once it may.
        case page
        /// A script made it: here it is.
        case bytes(Data)
    }

    enum Choice {
        /// This task has it; the page stays.
        case taken(UUID, (any WebProxySink)?)
        /// The user picked another engine, which requests the file again: dropped, the page stays.
        case elsewhere
        /// Not a download after all: the page gets the response as if nothing happened.
        case page
    }

    let content: Content
    /// How to ask again, where that can be done; the page's own files only say where they were.
    let request: TaskRequest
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
    /// How much of it is here already, while the window asks.
    let received: (@MainActor () -> Int64)?

    private var answer: CheckedContinuation<Choice, Never>?
    private var decided: Choice?

    init(_ content: Content, request: TaskRequest, name: String, size: Int64?, type: String?, resumable: Bool,
         note: String? = nil, knowsName: Bool = true, received: (@MainActor () -> Int64)? = nil) {
        self.content = content
        self.request = request
        self.received = received
        self.name = name
        self.size = size
        self.type = type
        self.resumable = resumable
        if case .arriving = content { replayable = request.method == "GET" } else { replayable = false }
        self.note = note
        self.knowsName = knowsName
    }

    /// What only the page can make: a file of its own (`blob:`, `data:`), or a form's answer.
    static func made(by url: URL?, method: String) -> HeldResponse {
        let own = url.map { $0.scheme == "blob" || $0.scheme == "data" } ?? true
        // A `data:` address is the whole file: only that it is one is kept.
        let address = url.flatMap { $0.scheme == "data" ? URL(string: "data:,") : $0 } ?? URL(string: "about:blank")!
        return HeldResponse(.page, request: TaskRequest(url: address, method: method.uppercased()),
                            name: own ? L("File made by the page") : (url.flatMap { FileNames.name(from: $0) } ?? "download"), size: nil, type: nil, resumable: false,
                            note: L("It downloads only in the foreground and can't be resumed if interrupted."),
                            knowsName: false)
    }

    nonisolated var kind: TaskHandleKind { engine == .http ? .response : .pageDownload }
    nonisolated var engine: EngineRef { if case .arriving = content { .http } else { .webObject } }
    var gone: String? { decided == nil ? nil : L("This download has already ended. Go back to the page and tap it again") }

    func stringify() -> String {
        var lines = knowsName ? [name] : []
        switch content {
        case .bytes:
            lines.append(size.map { L("File made by a script, \(Bytes.string($0))") } ?? L("File made by a script"))
        case .page:
            lines.append(!["http", "https"].contains(request.url.scheme ?? "") ? L("File made by the page itself") : L("Form sent by the page (\(request.method))"))
        case .arriving:
            let got = received?() ?? 0
            lines.append(got > 0 ? L("Downloading, \(Bytes.string(got)) received so far") : L("The server has responded; nothing received yet"))
            lines.append(size.map { L("\(Bytes.string($0)) in total") } ?? L("Total size unknown"))
            if request.method != "GET" { lines.append(L("Method: \(request.method)")) }
        }
        if let type { lines.append(L("Type: \(type)")) }
        lines.append(resumable ? L("Can be resumed if interrupted") : L("Can't be resumed if interrupted"))
        if ["http", "https"].contains(request.url.scheme ?? "") { lines.append(request.url.absoluteString) }
        return lines.joined(separator: "\n")
    }

    /// The same for the new-task window.
    var offer: EngineOffer { EngineOffer(request, name: name, size: size) }

    func wait() async -> Choice {
        if let decided { return decided }
        return await withCheckedContinuation { answer = $0 }
    }

    func release() { decide(.page) }
    func discard() { decide(.elsewhere) }
    /// For the WebKit engine: this task has it.
    func take(_ taskID: UUID) { decide(.taken(taskID, nil)) }

    /// The first answer counts (the window closing afterwards says `page` again).
    private func decide(_ choice: Choice) {
        guard decided == nil else { return }
        decided = choice
        answer?.resume(returning: choice)
        answer = nil
    }
}

extension HeldResponse: ArrivingResponse {
    func arrive(in engine: URLSessionEngine, taskID: UUID, entryID: UUID) throws {
        guard case .arriving(let begin) = content, decided == nil else { throw CancellationError() }
        decide(.taken(taskID, try begin(engine, taskID, entryID)))
    }
}

/// A held response the user sent to another engine: stopped at once, nothing is saved.
final class DroppedResponse: WebProxySink, @unchecked Sendable {
    func begin(cancel: @escaping @Sendable () -> Void) { cancel() }
    func receive(_ data: Data) {}
    func finish(_ error: (any Error)?) {}
}

/// A request the proxy saw that carries media (plan section 10, sniffing): what the `sniff` event and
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
    /// media the plugin asked for; taken over when it is a download (plan section 10), which the plugin
    /// says. It waits here meanwhile, its body held by the proxy, until the user answered, too.
    func proxied(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
        guard let url = URL(string: request.url), (200..<400).contains(status) else { return .pass }
        var headers: [String: String] = [:]
        for field in fields where headers[field.name.lowercased()] == nil { headers[field.name.lowercased()] = field.value }
        let tab = tab(for: request)
        guard status < 300 else {
            // Not changed since the last time: found again, as what it was then.
            if status == 304, let tab {
                if let last = sniffed[tab.id]?.last(where: { $0.url == url }) {
                    note(last.media, url, request: request, headers: headers.merging(["content-type": last.type, "content-length": last.size.map(String.init)].compactMapValues { $0 }) { $1 }, tab: tab)
                } else {
                    sniff(url, request: request, headers: headers, tab: tab)
                }
            }
            if web.sniffs("fullscreen"), let tab, let to = headers["location"].flatMap({ URL(string: $0, relativeTo: url)?.absoluteURL }) { tab.sentOn(url, to: to) }
            return .pass
        }
        if !(web.sniff ?? []).isEmpty, let tab { sniff(url, request: request, headers: headers, tab: tab) }
        // Pages fetch files for themselves (a PDF viewer): only navigations.
        guard request.navigation, status != 204, status != 206, let tab else { return .pass }
        let head = PageResponse(url: url, status: status, headers: headers, name: Self.filename(headers["content-disposition"]))
        let decision = await takeOver(url, request: request, headers: headers, head: head, tab: tab)
        if case .take = decision { tab.takenAway[url] = Date() }
        return decision
    }

    /// Which tab sent a request: a navigation goes to the tab loading that URL; anything else to the
    /// tab whose page is the referrer (or its origin, which is all a cross-origin referrer carries).
    /// The proxy only knows the plugin, so this is a guess; the active tab when nothing matches.
    func tab(for request: WebProxyRequest) -> BrowserTab? {
        let url = URL(string: request.url)
        if request.document, let tab = tabs.first(where: { $0.requestedURL == url || $0.pageURL == url }) { return tab }
        let referrer = request.referrer.flatMap(URL.init(string:))
        if let referrer, let tab = tabs.first(where: { $0.pageURL == referrer }) { return tab }
        // A task's page, or one its program opened: that program hears of it, not this browser.
        if request.document, taskTabs.contains(where: { $0.requestedURL == url || $0.pageURL == url }) { return nil }
        if model?.programPages.sent((url, request.document, referrer), of: plugin.id) == true { return nil }
        if let referrer {
            let origin = Self.origin(referrer)
            // What a task's page asks for is nobody's download.
            if taskTabs.contains(where: { $0.pageURL.map(Self.origin) == origin }) { return nil }
            if let active, active.pageURL.map(Self.origin) == origin { return active }
            if let tab = tabs.first(where: { $0.pageURL.map(Self.origin) == origin }) { return tab }
        }
        return active
    }

    static func origin(_ url: URL) -> String {
        "\(url.scheme ?? "")://\(url.host ?? "")\(url.port.map { ":\($0)" } ?? "")"
    }

    /// The headers worth sending again: what the page sent, without its login (cookies come from the
    /// plugin's store when the request is made, plan section 9) and without the proxy's own.
    static func reusableHeaders(_ fields: [WebProxyHead.Field]) -> [String: String] {
        let dropped: Set<String> = ["cookie", "authorization", "proxy-authorization", "proxy-connection", "host",
                                    "content-length", "connection", "keep-alive", "te", "upgrade", "range", "if-range",
                                    "if-modified-since", "if-none-match", "if-unmodified-since", "if-match",
                                    "accept-encoding", "transfer-encoding", "expect"]
        var headers: [String: String] = [:]
        for field in fields where !dropped.contains(field.name.lowercased()) && !field.name.lowercased().hasPrefix("sec-") {
            headers[field.name] = field.value
        }
        return headers
    }

    // MARK: Taking a download over (plan section 10, takeover by the proxy)

    private func fields(_ headers: [String: String]) -> [WebProxyHead.Field] {
        headers.map { WebProxyHead.Field($0.key, $0.value) }
    }

    private func takeOver(_ url: URL, request: WebProxyRequest, headers: [String: String], head: PageResponse,
                          tab: BrowserTab) async -> WebProxyDecision {
        let handling = handling(.page)
        guard handling == .event || (handling == .on && head.isFile), let model else { return .pass }
        // The proxy hands a taken body on decoded; one in a coding it can't undo stays with the page.
        guard WebProxyContentCoding.canDecode(fields(headers)) else { return .pass }
        let encoded = !WebProxyContentCoding.codings(fields(headers)).isEmpty
        let name = FileNames.sanitize(head.name ?? FileNames.name(from: url) ?? url.host ?? "download")
        let size = encoded ? nil : head.length
        let etag = headers["etag"].flatMap { $0.hasPrefix("W/") ? nil : $0 }
        let validator = etag ?? headers["last-modified"]
        let resumable = request.method.uppercased() == "GET" && !encoded
            && ((headers["accept-ranges"] ?? "").lowercased().contains("bytes") || validator != nil)
        let taskRequest = TaskRequest(url: url, method: request.method.uppercased(), headers: Self.reusableHeaders(request.fields),
                                      cookies: TaskRequest.jar)
        let origin = TaskSource(pluginID: plugin.id, originURL: tab.pageURL)
        let line = EngineOffer(taskRequest, name: name, size: size)
        let held = HeldResponse(.arriving { engine, task, entry in
            ProxyDownloadSink(try engine.adopt(taskID: task, entryID: entry, resumable: resumable, validator: validator))
        }, request: taskRequest, name: name, size: size, type: head.type, resumable: resumable)
        var isTaken = false
        if handling == .event {
            // The operation logic says; the proxy holds the response meanwhile (nothing of it moves).
            let answer = await tell(url, line: line, handle: held, response: head, resumable: resumable, asked: false, source: .page,
                                    method: taskRequest.method, from: tab)
            isTaken = answer == .taken
            if answer == .left || (answer == .unanswered && !head.isFile) {
                tab.giveBack(url)
                return .pass
            }
        }
        // Asked first, taken after (plan section 7, new tasks always go through the user): the proxy holds the response
        // while the new-task window is up, so "Cancel" can still give it to the page.
        if !isTaken {
            model.presentNewTask(NewTaskRequest(subject: .request(line, held: held), source: origin))
        }
        switch await held.wait() {
        case .page:
            tab.giveBack(url)
            return .pass
        case .taken(_, let sink?):
            capturedCount += 1
            return .take(sink)
        case .elsewhere, .taken:
            return .take(DroppedResponse())
        }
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

    // MARK: Sniffing (plan section 10, sniffing)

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

    /// What was found of an address a player on the page has: the server may have sent it on to another one.
    func found(_ url: URL, in tab: BrowserTab) -> SniffedRequest? {
        let here = sniffedHere(tab)
        var url = url, seen: Set<URL> = []
        while seen.insert(url).inserted {
            if let item = here.last(where: { $0.url == url }) { return item }
            guard let next = tab.redirects[url] else { break }
            url = next
        }
        return nil
    }

    /// The request for a video on the page: as it was found, or else as the page would ask for it.
    func request(for url: URL, found: SniffedRequest?, in tab: BrowserTab) -> PluginRequestRef {
        if let found, let request = sniffedRequest(found.ref) { return request }
        var headers: [String: String] = [:]
        if let page = tab.pageURL { headers["Referer"] = page.absoluteString }
        if let userAgent { headers["User-Agent"] = userAgent }
        return PluginRequestRef(request: TaskRequest(url: url, headers: headers, cookies: TaskRequest.jar), name: FileNames.name(from: url),
                                engine: ["hls", "dash"].contains(Self.media(url, type: nil) ?? "") ? EngineRef.hls.id : nil)
    }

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
