import DMCore
import DMRuntime
import DMWeb
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A web view as a page of the port.
@MainActor
final class WebViewPage: BrowserPage {
    /// An error of Android's own names (`net::ERR_...`), with what others call it.
    private static let codes: [Int: URLError.Code] = [
        -2: .cannotFindHost, -6: .cannotConnectToHost, -7: .networkConnectionLost, -8: .timedOut, -9: .httpTooManyRedirects, -10: .unsupportedURL,
        -11: .secureConnectionFailed, -12: .badURL,
    ]

    weak var delegate: (any BrowserPageDelegate)?
    let number: Int
    let options: BrowserPageOptions
    let webViewContent: WebViewContent
    var content: any WebContent { webViewContent }
    let own: WebViewProfile
    var profile: any WebProfile { own }
    var port: String { engine.port }
    private unowned let engine: WebViewEngine

    private(set) var url: URL?
    private(set) var documentURL: URL?
    private(set) var title = ""
    private(set) var isLoading = false
    private(set) var progress = 0.0
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isSecure = false

    /// A page load is under way, and nothing of it is there yet.
    var isComing: Bool { isLoading && !isCommitted }
    private var isCommitted = false
    private var isClosed = false
    private var frames: [Int: PageFrame] = [:]
    /// Scripts of the next document run already, and it is not told of yet.
    private var isNew = false
    /// Functions that run, by their number. They end with the document.
    private var calls: [Int: CheckedContinuation<JSHostValue, any Error>] = [:]
    private var lastCall = 0
    /// Links the user (or the page) just followed that are to be saved, and as what.
    private var saved: (url: String, name: String, at: Date)?
    private var followed: (url: String, at: Date)?
    private var menu: [WebMenuItem] = []

    init(_ number: Int, _ profile: WebViewProfile, _ options: BrowserPageOptions, _ content: WebViewContent, _ engine: WebViewEngine) {
        (self.number, own, self.options, webViewContent, self.engine) = (number, profile, options, content, engine)
        content.add(self)
    }

    deinit {
        guard !isClosed else { return }
        let number = number
        Task { @MainActor in Kotlin.ask("web/close", ["page": .number(Double(number))]) }
    }

    @discardableResult
    private func ask(_ what: String, _ values: [String: JSONValue] = [:]) -> JSONValue? { Kotlin.ask("web/" + what, values.merging(["page": .number(Double(number))]) { $1 }) }
    /// The same, once there is a web view.
    private func tell(_ what: String, _ values: [String: JSONValue] = [:]) { engine.whenReady { [weak self] in if let self, !isClosed { ask(what, values) } } }

    func make() {
        engine.whenReady { [weak self] in
            guard let self, !isClosed else { return }
            ask("make", ["profile": .string(own.name), "user": .string(engine.crossing.credential.user(uid: own.number)), "password": .string(engine.crossing.credential.secret),
                         "agent": options.agent.flatMap { $0.isEmpty ? nil : .string($0) } ?? .null, "agentSuffix": options.agentSuffix.map(JSONValue.string) ?? .null,
                         "needsTap": .bool(options.needsTapToPlay), "inspectable": .bool(options.isInspectable), "serves": .bool(options.server != nil),
                         "width": .number(Double(options.size.width)), "height": .number(Double(options.size.height))])
            webViewContent.install(on: self)
        }
    }

    // MARK: Going somewhere

    func load(_ request: URLRequest) {
        guard let url = request.url else { return }
        coming(url)
        decide(WebNavigation(request: request, target: .main)) { [weak self] answer in
            guard let self, self.url == url else { return }
            switch answer {
            case .allow, .allowHere: send(request)
            case .cancel, .download: settled()
            }
        }
    }

    private func send(_ request: URLRequest) {
        webViewContent.send()
        tell("load", ["url": .string(Self.outside(request.url!)), "method": .string(request.httpMethod ?? "GET"), "headers": .object((request.allHTTPHeaderFields ?? [:]).mapValues(JSONValue.string)),
                      "body": request.httpBody.map { .string($0.base64EncodedString()) } ?? .null])
    }

    /// Asks whether to go there. The answer comes at once, if the app has it at once.
    private func decide(_ navigation: WebNavigation, _ then: @escaping @MainActor (WebNavigationAnswer) -> Void) {
        guard let delegate else { return then(.allow) }
        _ = Task.immediate { @MainActor in then(await delegate.page(self, decide: navigation)) }
    }

    private func coming(_ url: URL) {
        isCommitted = false
        change(\.url, url, .url)
        change(\.progress, 0.1, .progress)
        change(\.isLoading, true, .loading)
    }

    /// Nothing comes any more; the page there was is the page.
    private func settled() {
        isCommitted = true
        change(\.url, documentURL, .url)
        change(\.isLoading, false, .loading)
    }

    private func change<T: Equatable>(_ path: ReferenceWritableKeyPath<WebViewPage, T>, _ value: T, _ what: PageChange) {
        guard self[keyPath: path] != value else { return }
        self[keyPath: path] = value
        delegate?.page(self, changed: what)
    }

    /// The app's proxy knows how it ended: the web view was told that there is no new page.
    func nothingCame(_ code: URLError.Code?) {
        let to = url
        settled()
        delegate?.page(self, failed: WebFailure(url: to, message: code.map { URLError($0).localizedDescription } ?? "", code: code, isProvisional: true, isDownload: code == nil))
    }

    func perform(_ action: ProgramPageAction) {
        switch action {
        case .back: tell("go", ["action": .string("back")])
        case .forward: tell("go", ["action": .string("forward")])
        case .reload: tell("go", ["action": .string("reload")])
        case .stop: tell("go", ["action": .string("stop")])
        }
    }

    // MARK: A plug-in's own pages: the web view needs a real address for them (`Page.kt`)

    private static let ownHost = ".ext.indium.invalid"
    private static func outside(_ url: URL) -> String {
        guard url.scheme?.lowercased() == PluginPageServer.scheme, let host = url.host else { return url.absoluteString }
        return "https://\(host)\(ownHost)" + url.absoluteString.dropFirst("\(PluginPageServer.scheme)://\(host)".count)
    }
    private static func inside(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text) else { return nil }
        guard let host = url.host, host.hasSuffix(ownHost) else { return url }
        return URL(string: "\(PluginPageServer.scheme)://\(host.dropLast(ownHost.count))" + text.dropFirst("https://\(host)".count))
    }

    // MARK: Scripts

    func call(_ body: String, _ arguments: [String: JSHostValue], in world: WebWorld, frame: PageFrame?) async throws -> JSHostValue {
        guard !isClosed else { throw JSHostError("Error", "the page is closed") }
        let names = arguments.keys.sorted()
        lastCall += 1
        let id = lastCall
        var text = "async (\(names.joined(separator: ", "))) => {\n\(body)\n}", values = names.map { arguments[$0]!.jsonString }
        if !engine.hasWorlds, let name = world.name {
            text = "async (\((["webkit"] + names).joined(separator: ", "))) => {\n\(body.replacingOccurrences(of: "window.webkit", with: "webkit"))\n}"
            values.insert("window['\(engine.port)'].kit[\(JSHostValue.string(name).jsonString)]", at: 0)
        }
        let script = "window['\(engine.port)'].end(\(id), (\(text))(\(values.joined(separator: ", ")))); 1"
        return try await withCheckedThrowingContinuation { done in
            calls[id] = done
            tell("run", ["script": .string(script), "world": .string(world.name ?? ""), "frame": Self.number(of: frame).map { .number(Double($0)) } ?? .null, "call": .number(Double(id))])
        }
    }

    func run(_ script: String, in world: WebWorld, frame: PageFrame?) {
        tell("run", ["script": .string(webViewContent.dressed(script, world)), "world": .string(world.name ?? ""), "frame": Self.number(of: frame).map { .number(Double($0)) } ?? .null])
    }

    private final class FrameNumber { let value: Int; init(_ value: Int) { self.value = value } }
    private static func number(of frame: PageFrame?) -> Int? { frame.flatMap { $0.isMain ? nil : ($0.handle as? FrameNumber)?.value } }

    private func ended(_ id: Int, _ result: Result<JSHostValue, any Error>) { calls.removeValue(forKey: id)?.resume(with: result) }
    private func endCalls(_ why: String) {
        let all = calls
        calls = [:]
        for call in all.values { call.resume(throwing: JSHostError("Error", why)) }
    }

    /// The document is another one: nothing of the last goes on.
    private func left() {
        frames = [:]
        endCalls("the page is gone")
    }

    /// What a script posted (`agent.js`).
    func message(_ from: Int, _ data: Data) {
        guard let message = try? JSHostValue.parse(data) else { return }
        if let id = message["end"]?.intValue {
            if let error = message["error"]?.stringValue { return ended(id, .failure(JSHostError("Error", error))) }
            return ended(id, .success(message["value"] ?? .null))
        }
        guard let name = message["say"]?.stringValue, let world = message["in"]?.stringValue, let known = frames[from] else { return }
        guard let ear = webViewContent.ears[world.isEmpty ? .page : .named(world)]?[name] else { return }
        let url = Self.inside(message["at"]?.stringValue) ?? known.url
        let frame = PageFrame(isMain: known.isMain, url: url, host: url?.host ?? known.host, handle: known.handle)
        let heard = WebMessage(body: (message["body"] ?? .null).plain, frame: frame)
        switch ear {
        case .hears(let hear): hear(self, heard)
        case .answers(let hear):
            let number = message["ask"] ?? .null
            hear(self, heard) { [weak self] value, error in
                let answer = JSHostValue.object(["answer": number, "value": JSHostValue(any: value) ?? .null, "error": error.map(JSHostValue.string) ?? .null])
                self?.tell("post", ["frame": .number(Double(from)), "world": .string(world), "text": .string(answer.jsonString)])
            }
        }
    }

    // MARK: The rest of the port

    func isPlaying() async -> Bool {
        let look = "return [...document.querySelectorAll('video, audio')].some((media) => !media.paused && !media.ended && media.readyState > 2)"
        return await withTaskGroup(of: Bool.self) { group in
            for frame in [nil] + frames.values.filter({ !$0.isMain }).map(Optional.some) {
                group.addTask { @MainActor in (try? await self.call(look, [:], in: .page, frame: frame))?.boolValue == true }
            }
            // A frame that went meanwhile never answers.
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                return false
            }
            var left = frames.values.filter { !$0.isMain }.count + 1
            for await plays in group {
                if plays { group.cancelAll(); return true }
                left -= 1
                if left == 0 { break }
            }
            group.cancelAll()
            return false
        }
    }
    func pausePlayback() { tell("pause") }
    func runsUnseen() { tell("unseen") }
    func swipesBack(_ on: Bool) {}
    func hide(size: CGSize?) { tell("hide", ["width": .number(Double(size?.width ?? 0)), "height": .number(Double(size?.height ?? 0))]) }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        endCalls("the page is closed")
        Kotlin.ask("web/close", ["page": .number(Double(number))])
        engine.gone(number)
        delegate = nil
    }

    // MARK: From Kotlin

    func opens(_ url: URL, _ made: WebViewPage) -> Bool {
        var isWanted = false
        let link = followed.map { $0.at.timeIntervalSinceNow > -2 } == true
        _ = delegate?.page(self, opens: WebNavigation(request: URLRequest(url: url), target: .window, isLink: link)) {
            isWanted = true
            return made
        }
        return isWanted
    }

    func heard(_ what: String, _ values: [String: JSONValue]) -> String? {
        let url = Self.inside(values["url"]?.stringValue)
        switch what {
        case "decide":
            guard let url else { return "cancel" }
            var request = URLRequest(url: url)
            request.httpMethod = values["method"]?.stringValue ?? "GET"
            for (name, value) in values["headers"]?.objectValue ?? [:] { request.setValue(value.stringValue, forHTTPHeaderField: name) }
            let isMain = values["main"]?.boolValue != false
            let isLink = followed.map { $0.url == values["url"]?.stringValue && $0.at.timeIntervalSinceNow > -5 } == true
            var answer: WebNavigationAnswer?, isLate = false
            decide(WebNavigation(request: request, target: isMain ? .main : .frame, isLink: isLink)) { [weak self] said in
                answer = said
                guard isLate, let self else { return }
                let goes = switch said { case .allow, .allowHere: true; default: false }
                tell("decided", ["number": values["number"] ?? .null, "goes": .bool(goes)])
                if goes, isMain { coming(url) }
            }
            isLate = true
            switch answer {
            case .allow, .allowHere:
                if isMain { coming(url) }
                if case .allow = answer { return "allow" }
                return "here"
            case .cancel, .download: return "cancel"
            case nil: return "wait"
            }
        case "started":
            if let url { coming(url) }
            delegate?.pageStarted(self)
        case "committed":
            isCommitted = true
            if !isNew { left() }
            isNew = false
            documentURL = url
            change(\.url, url, .url)
            if values["again"]?.boolValue != true { change(\.title, "", .title) }
            delegate?.pageCommitted(self)
        case "finished":
            settled()
            delegate?.pageFinished(self)
        case "nothing":
            // It ended, and there is no other page: the server said so, or it is a download.
            guard isComing else { return nil }
            nothingCame(nil)
        case "failed":
            let code = values["code"]?.intValue ?? 0, text = values["text"]?.stringValue ?? "", why = failure(code, text, url)
            let certificate = values["certificate"]?.stringValue.flatMap { Data(base64Encoded: $0) }
            settled()
            delegate?.page(self, failed: WebFailure(url: url, message: why.map { URLError($0).localizedDescription } ?? text, code: why, isProvisional: true, certificate: certificate))
        case "moved":
            // Within the document, or back to it.
            documentURL = url
            if !isComing { change(\.url, url, .url) }
        case "title": change(\.title, values["title"]?.stringValue ?? "", .title)
        case "progress": if isLoading { change(\.progress, values["progress"]?.numberValue ?? 0, .progress) }
        case "history":
            change(\.canGoBack, values["back"]?.boolValue == true, .history)
            change(\.canGoForward, values["forward"]?.boolValue == true, .history)
        case "secure": change(\.isSecure, values["secure"]?.boolValue == true, .security)
        case "frame":
            guard let id = values["frame"]?.intValue else { return nil }
            if values["main"]?.boolValue == true {
                left()
                isNew = true
            }
            frames[id] = PageFrame(isMain: values["main"]?.boolValue == true, url: url, host: url?.host ?? values["origin"]?.stringValue.flatMap { URL(string: $0)?.host } ?? "", handle: FrameNumber(id))
        case "unran": if let id = values["call"]?.intValue { ended(id, .failure(JSHostError("Error", values["text"]?.stringValue ?? "the script cannot run in this page"))) }
        case "link":
            guard let link = values["url"]?.stringValue else { return nil }
            followed = (link, Date())
            if values["save"]?.boolValue == true { saved = (link, values["name"]?.stringValue ?? "", Date()) }
        case "closed": delegate?.pageClosed(self)
        case "died":
            endCalls("the page is gone")
            settled()
            delegate?.pageDied(self)
        case "trusts":
            guard let leaf = values["certificate"]?.stringValue.flatMap({ Data(base64Encoded: $0) }), let host = values["host"]?.stringValue else { return nil }
            return delegate?.page(self, trusts: WebCertificate(host: host, port: values["port"]?.intValue ?? 443, leaf: leaf)) == true ? "yes" : nil
        case "says":
            let number = values["number"] ?? .null, frame = PageFrame(isMain: url == documentURL, url: url, host: url?.host ?? "")
            Task {
                let yes = await delegate?.page(self, says: values["text"]?.stringValue ?? "", asks: values["asks"]?.boolValue == true, in: frame) ?? false
                Kotlin.ask("web/said", ["number": number, "yes": .bool(yes)])
            }
        case "menu":
            menu = url.flatMap { delegate?.page(self, menuFor: $0) } ?? []
            return JSHostValue.array(menu.map { .object(["title": .string($0.title), "symbol": .string($0.symbol)]) }).jsonString
        case "chosen":
            if let index = values["index"]?.intValue, menu.indices.contains(index) { menu[index].run() }
            menu = []
        case "files": return delegate?.pageMayPickFiles(self) == true ? "yes" : nil
        case "download": if let url { download(url, values) }
        case "serve": serve(values)
        default: break
        }
        return nil
    }

    private func failure(_ code: Int, _ text: String, _ url: URL?) -> URLError.Code? {
        if text.contains("INTERNET_DISCONNECTED") { return .notConnectedToInternet }
        // The profile's own way failed: it knows better.
        if text.contains("TUNNEL") || text.contains("PROXY"), let host = url?.host {
            return engine.crossing.failure(own.number, host: host, port: url?.port ?? 443) ?? .cannotConnectToHost
        }
        if text.contains("EMPTY_RESPONSE") { return .networkConnectionLost }
        if text.contains("CERT_DATE_INVALID") { return .serverCertificateHasBadDate }
        if text.contains("ERR_CERT") { return .serverCertificateUntrusted }
        return Self.codes[code]
    }

    private func serve(_ values: [String: JSONValue]) {
        guard let server = options.server, let url = Self.inside(values["url"]?.stringValue) else { return }
        var headers = (values["headers"]?.objectValue ?? [:]).compactMapValues(\.stringValue)
        for name in headers.keys where name.lowercased() == "x-indium-body" { headers[name] = nil }
        let request = PluginHTTPRequest(method: values["method"]?.stringValue ?? "GET", path: url.path, query: url.query, headers: headers,
                                        body: values["body"]?.stringValue.flatMap { Data(base64Encoded: $0) })
        Task {
            let answer = await server.respond(to: request)
            Kotlin.ask("web/served", ["number": values["number"] ?? .null, "status": .number(Double(answer.status)), "headers": .object(answer.headers.mapValues(JSONValue.string)),
                                      "body": .string(answer.body.base64EncodedString())])
        }
    }

    // MARK: Downloads

    /// The web view has something it does not show, and leaves it to the app.
    private func download(_ url: URL, _ values: [String: JSONValue]) {
        let wasComing = isComing
        func ended() {
            if wasComing, isComing { nothingCame(nil) } else { delegate?.page(self, failed: WebFailure(url: url, message: "", isProvisional: true, isDownload: true)) }
        }
        if engine.wasTaken(url, from: own) { return ended() }
        let asked = saved.flatMap { $0.url == values["url"]?.stringValue && $0.at.timeIntervalSinceNow > -30 ? $0 : nil }
        saved = nil
        let isOwn = ["blob", "data"].contains(url.scheme?.lowercased() ?? "")
        var response = WebResponse(url: url, type: values["type"]?.stringValue, name: asked.map(\.name).flatMap { $0.isEmpty ? nil : $0 } ?? values["name"]?.stringValue,
                                   size: values["size"]?.intValue.flatMap { $0 > 0 ? Int64($0) : nil }, canShow: false)
        if let type = response.type { response.headers["content-type"] = type }
        if let disposition = values["disposition"]?.stringValue, !disposition.isEmpty { response.headers["content-disposition"] = disposition }
        if let size = response.size { response.headers["content-length"] = "\(size)" }
        let made = WebViewDownload(self, response)
        if isOwn || asked != nil {
            decide(WebNavigation(request: URLRequest(url: url), target: .main, isLink: true, isDownload: true)) { [weak self] answer in
                guard let self else { return }
                if case .download = answer { begin(made) }
                ended()
            }
            return
        }
        _ = Task.immediate { @MainActor in
            if case .download = await delegate?.page(self, decide: response) ?? .cancel { begin(made) }
            ended()
        }
    }

    private func begin(_ download: WebViewDownload) { if let delegate { delegate.page(self, began: download) } else { download.cancel() } }
}

extension JSHostValue {
    /// As `WebMessage.body` has it.
    var plain: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .number(let value): value
        case .string(let value): value
        case .array(let all): all.map(\.plain)
        case .object(let all): all.mapValues(\.plain)
        }
    }
}

/// What only the page has (`blob:`, `data:`): its script hands it over, piece by piece.
@MainActor
final class WebViewDownload: PageDownload {
    private static let piece = 3 << 20
    private weak var page: WebViewPage?
    private let response: WebResponse
    private var work: Task<Void, Never>?

    init(_ page: WebViewPage, _ response: WebResponse) { (self.page, self.response) = (page, response) }

    var url: URL? { response.url }
    func cancel() { work?.cancel() }

    func save(to place: @escaping @MainActor (WebResponse) async -> URL?, progress: @escaping @MainActor (Int64, Int64?) -> Void, done: @escaping @MainActor (Error?) -> Void) {
        work = Task {
            do {
                try await save(place, progress)
                done(nil)
            } catch { done(error) }
        }
    }

    private func save(_ place: @MainActor (WebResponse) async -> URL?, _ progress: @MainActor (Int64, Int64?) -> Void) async throws {
        guard let page, let url, ["blob", "data"].contains(url.scheme?.lowercased() ?? "") else { throw UserFacingError(L("Not supported by this version")) }
        let port = JSHostValue.string(page.port), from = JSHostValue.string(url.absoluteString), key = JSHostValue.string(UUID().uuidString)
        let facts = try await page.call("""
        const hub = window[port], blob = await (hub.blobs?.get(from) ?? fetch(from).then((answer) => answer.blob()));
        hub.blobs?.delete(from);
        (hub.kept ??= new Map()).set(key, blob);
        return { size: blob.size, type: blob.type };
        """, ["port": port, "from": from, "key": key], in: .page, frame: nil)
        let size = facts["size"]?.intValue ?? 0
        defer { page.run("window[\(port.jsonString)].kept.delete(\(key.jsonString))", in: .page, frame: nil) }
        var response = response
        response.size = Int64(size)
        if response.type?.isEmpty != false { response.type = facts["type"]?.stringValue }
        guard let file = await place(response) else { throw CancellationError() }
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var at = 0
        while at < size {
            try Task.checkCancellation()
            let text = try await page.call("""
            const reader = new FileReader(), part = window[port].kept.get(key).slice(at, at + size);
            return await new Promise((resolve, reject) => {
              reader.onload = () => resolve(reader.result.slice(reader.result.indexOf(',') + 1));
              reader.onerror = () => reject(reader.error);
              reader.readAsDataURL(part);
            });
            """, ["port": port, "key": key, "at": .number(Double(at)), "size": .number(Double(Self.piece))], in: .page, frame: nil)
            guard let data = text.stringValue.flatMap({ Data(base64Encoded: $0) }), !data.isEmpty else { throw URLError(.cannotDecodeContentData) }
            try handle.write(contentsOf: data)
            at += data.count
            progress(Int64(at), Int64(size))
        }
    }
}
