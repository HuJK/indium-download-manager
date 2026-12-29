import CWebView2
import DMCore
import DMRuntime
import DMSockets
import DMWeb
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A web view as a page of the port.
///
/// The engine is asked over its DevTools protocol, but never told to announce its script contexts (`Runtime.enable`): a page can find that
/// out, and some that look for robots do. So each document gets a channel of its own once it is there (`connect`).
@MainActor
public final class WebView2Page: BrowserPage {
    public weak var delegate: (any BrowserPageDelegate)? { didSet { mayPickFiles() } }
    public var content: any WebContent { shared }
    public var profile: any WebProfile { own }
    let shared: WebView2Content, own: WebView2Profile
    private let options: BrowserPageOptions
    /// Its web view's.
    let number = Web.number()

    public private(set) var url: URL?
    public private(set) var documentURL: URL?
    public private(set) var title = ""
    public private(set) var isLoading = false
    public private(set) var progress = 0.0
    public private(set) var canGoBack = false, canGoForward = false
    public private(set) var isSecure = false

    private(set) var isClosed = false, isReady = false
    /// Why there is no web view.
    private var trouble: String?
    /// What was asked of it, in order.
    private var line = Task<Void, Never> {}

    init(_ profile: WebView2Profile, _ options: BrowserPageOptions, _ content: WebView2Content) {
        (own, self.options, shared) = (profile, options, content)
        profile.add(self)
        content.add(self)
    }

    deinit {
        let number = number
        Task { @MainActor in Web.forget(number) }
        indium_web_page_end(number)
    }

    private func inLine(_ work: @escaping @MainActor () async -> Void) {
        let before = line
        line = Task {
            await before.value
            if !isClosed { await work() }
        }
    }

    // MARK: Its beginning and end

    private static let events = [
        "Fetch.requestPaused", "Fetch.authRequired", "Page.frameNavigated", "Page.navigatedWithinDocument", "Page.frameDetached", "Page.domContentEventFired", "Page.loadEventFired",
        "Page.frameRequestedNavigation", "Runtime.bindingCalled", "Security.visibleSecurityStateChanged", "Target.attachedToTarget", "Target.detachedFromTarget",
    ]

    func begin() {
        inLine { [self] in
            do {
                let place = try await own.begin()
                guard !isClosed else { return }
                trouble = nil
                let made = number
                Web.listen(made) { [weak self] in self?.hear($0) }
                indium_web_page(made, place, options.agent ?? "", options.agentSuffix ?? "", options.isInspectable ? 1 : 0, Int32(options.size.width), Int32(options.size.height))
                Self.events.forEach { indium_web_listen(made, $0) }
                if options.needsTapToPlay { indium_web_do(made, "mute", 0) }
                let tree = try await ask("Page.getFrameTree")
                mainFrame = tree["frameTree"]?["frame"]?["id"]?.stringValue ?? ""
                await dress("")
                if let frame = tree["frameTree"]?["frame"] { frames[mainFrame] = Frame(frame, session: "") }
                isReady = true
                mayPickFiles()
            } catch { trouble = trouble ?? (error as? JSHostError)?.message ?? "\(error)" }
        }
    }

    /// When all that was asked so far is done.
    func ready() async { await line.value }

    public func close() {
        guard !isClosed else { return }
        isClosed = true
        delegate = nil
        frames.values.forEach { $0.isGone = true }
        frames = [:]
        Web.forget(number)
        indium_web_page_end(number)
    }

    // MARK: The protocol

    func ask(_ method: String, _ parameters: JSHostValue = [:], in session: String = "") async throws -> JSHostValue { try await begin(method, parameters, in: session).value() }
    /// It is asked when this returns.
    private func begin(_ method: String, _ parameters: JSHostValue, in session: String) -> Web.Answer {
        let number = number
        return Web.ask(number, session: session) { indium_web_call(number, session, method, parameters.jsonString, $0) }
    }
    /// What comes of it does not matter.
    private func send(_ method: String, _ parameters: JSHostValue = [:], in session: String = "") { indium_web_call(number, session, method, parameters.jsonString, 0) }

    /// Frames of other sites have a process, and a session, of their own.
    private var sessions: Set<String> = []

    private func dress(_ session: String) async {
        sessions.insert(session)
        send("Page.enable", in: session)
        await install(in: session)
        let document = JSHostValue.string("Document")
        send("Fetch.enable", ["handleAuthRequests": true, "patterns": [["urlPattern": "*", "resourceType": document, "requestStage": "Request"], ["urlPattern": "*", "resourceType": document, "requestStage": "Response"]]], in: session)
        send("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true, "filter": [["type": "iframe"], ["exclude": true]]], in: session)
        guard session.isEmpty else { return }
        send("Security.enable")
        // It is as if somebody saw it, all the time.
        send("Emulation.setFocusEmulationEnabled", ["enabled": true])
    }

    // MARK: Scripts

    private var installed: [String: [JSHostValue]] = [:]
    /// The worlds that a new document has scripts in.
    private var dressed: Set<WebWorld> = []
    private var isDue = false

    private func install(in session: String) async {
        for script in installed.removeValue(forKey: session) ?? [] { send("Page.removeScriptToEvaluateOnNewDocument", ["identifier": script], in: session) }
        let worlds = shared.worlds.filter(shared.needsAgent)
        dressed = Set(shared.worlds)
        var made: [JSHostValue] = []
        for (source, world) in worlds.map({ (shared.agent(in: $0), $0) }) + shared.scripts.map({ (shared.source($0), $0.world) }) {
            var parameters: [String: JSHostValue] = ["source": .string(source)]
            if let name = world.name { parameters["worldName"] = .string(name) }
            if let script = (try? await ask("Page.addScriptToEvaluateOnNewDocument", .object(parameters), in: session))?["identifier"] { made.append(script) }
        }
        installed[session] = made
    }

    /// Many come at once: the page gets them together, at the latest before it loads the next document.
    func scriptsChanged() {
        guard !isDue else { return }
        isDue = true
        inLine { [self] in
            isDue = false
            for session in sessions { await install(in: session) }
        }
    }

    func listenersChanged(in world: WebWorld) {
        scriptsChanged()
        for frame in frames.values where frame.contexts[world] != nil { join(frame, world) }
    }

    // MARK: Documents

    /// A document in a frame.
    final class Frame {
        let id: String, session: String, document: String
        var url: URL?
        /// Of its origin.
        let host: String
        /// The engine's number for a world's scripts in it.
        var contexts: [WebWorld: Task<Int, any Error>] = [:]
        /// The worlds that got scripts before the document's own ran.
        var dressed: Set<WebWorld> = []
        var channels: [WebWorld: String] = [:]
        var isGone = false

        init(_ frame: JSHostValue, session: String) {
            (id, self.session, document) = (frame["id"]?.stringValue ?? "", session, frame["loaderId"]?.stringValue ?? "")
            url = URL(string: (frame["url"]?.stringValue ?? "") + (frame["urlFragment"]?.stringValue ?? ""))
            host = frame["securityOrigin"]?.stringValue.flatMap(URL.init(string:))?.host ?? url?.host ?? ""
        }
    }

    private var mainFrame = ""
    private var frames: [String: Frame] = [:]
    /// By the names that documents call the app with.
    private var channels: [String: (frame: Frame, world: WebWorld)] = [:]

    private func forget(_ frame: Frame?) {
        guard let frame else { return }
        frame.isGone = true
        frame.channels.values.forEach { channels[$0] = nil }
        if frames[frame.id] === frame { frames[frame.id] = nil }
    }

    private func has(_ given: JSHostValue, session: String) -> Frame {
        let frame = Frame(given, session: session)
        if let known = frames[frame.id], known.document == frame.document, known.session == session, known.url == frame.url { return known }
        forget(frames[frame.id])
        frames[frame.id] = frame
        frame.dressed = dressed
        for world in shared.worlds where shared.needsAgent(in: world) { join(frame, world) }
        return frame
    }

    /// The channel of a world in a document, made or told what is new.
    @discardableResult
    private func join(_ frame: Frame, _ world: WebWorld) -> Task<Int, any Error> {
        let before = frame.contexts[world], new = Task { try await connect(frame, world, (try? await before?.value) ?? nil) }
        frame.contexts[world] = new
        return new
    }

    private func connect(_ frame: Frame, _ world: WebWorld, _ known: Int?) async throws -> Int {
        let context: Int
        if let known { context = known } else { context = try await find(frame, world) }
        guard shared.needsAgent(in: world) else { return context }
        let isNew = try await evaluate(shared.agent(in: world), in: context, of: frame)["result"]?["value"]?.boolValue == true
        if isNew, frame.dressed.contains(world) {
            // A window that a page opens for its own site keeps what it had when it was empty: the engine does not run them.
            for script in shared.scripts where script.world == world { _ = try? await evaluate(shared.source(script), in: context, of: frame) }
        }
        if frame.channels[world] == nil, shared.isHeard(in: world), !frame.isGone {
            let channel = "i" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            frame.channels[world] = channel
            channels[channel] = (frame, world)
            _ = try await ask("Runtime.addBinding", ["name": .string(channel), "executionContextId": .number(Double(context))], in: frame.session)
            _ = try await evaluate("globalThis[\(JSHostValue.string(WebView2Content.key).jsonString)].open('\(channel)')", in: context, of: frame)
        }
        return context
    }

    private func find(_ frame: Frame, _ world: WebWorld) async throws -> Int {
        // A world of the app's own is a way to the page's, which the engine does not number for us.
        let made = try await ask("Page.createIsolatedWorld", ["frameId": .string(frame.id), "worldName": .string(world.name ?? "indium")], in: frame.session)
        guard let context = made["executionContextId"]?.intValue else { throw Web.gone }
        if world.name != nil { return context }
        // (Its own: the frames of a page do this at the same time, and the first one that is done lets go of all in its group.)
        let group = JSHostValue.string(UUID().uuidString)
        let there = try await ask("Runtime.evaluate", ["expression": "document", "contextId": .number(Double(context)), "objectGroup": group], in: frame.session)
        let node = try await ask("DOM.describeNode", ["objectId": there["result"]?["objectId"] ?? .null], in: frame.session)
        let here = try await ask("DOM.resolveNode", ["backendNodeId": node["node"]?["backendNodeId"] ?? .null, "objectGroup": group], in: frame.session)
        send("Runtime.releaseObjectGroup", ["objectGroup": group], in: frame.session)
        // <process>.<context>.<object>
        guard let parts = here["object"]?["objectId"]?.stringValue?.split(separator: "."), parts.count == 3, let own = Int(parts[1]) else { throw Web.gone }
        return own
    }

    private func evaluate(_ script: String, in context: Int, of frame: Frame) async throws -> JSHostValue {
        guard !frame.isGone else { throw Web.gone }
        return try await ask("Runtime.evaluate", ["expression": .string(script), "contextId": .number(Double(context)), "userGesture": true, "returnByValue": true], in: frame.session)
    }

    private func frame(_ given: PageFrame?) async throws -> Frame {
        if let frame = given?.handle as? Frame { return frame }
        if !isReady { await line.value }
        guard let main = frames[mainFrame] else { throw trouble.map { JSHostError("Error", $0) } ?? Web.gone }
        return main
    }

    private func context(_ frame: Frame, _ world: WebWorld) async throws -> Int {
        guard !frame.isGone else { throw Web.gone }
        return try await (frame.contexts[world] ?? join(frame, world)).value
    }

    /// The scripts the app runs, one after another; not what they come to.
    private var turn = Task<Void, Never> {}

    private func inTurn(_ given: PageFrame?, _ world: WebWorld, _ method: String, _ parameters: @escaping @MainActor (_ context: JSHostValue) -> JSHostValue) -> Task<(Frame, Web.Answer), any Error> {
        let before = turn
        let new = Task { () throws -> (Frame, Web.Answer) in
            await before.value
            let frame = try await frame(given), context = try await context(frame, world)
            guard !frame.isGone else { throw Web.gone }
            return (frame, begin(method, parameters(.number(Double(context))), in: frame.session))
        }
        turn = Task { _ = try? await new.value }
        return new
    }

    public func call(_ body: String, _ arguments: [String: JSHostValue], in world: WebWorld, frame: PageFrame?) async throws -> JSHostValue {
        let names = arguments.keys.sorted()
        let function = """
        async function (\(names.joined(separator: ", "))) {
          try {
            const value = await (async () => {
        \(body)
            })();
            return '+' + (JSON.stringify(value === undefined ? null : value) ?? 'null');
          } catch (error) { return '-' + String(error?.message ?? error); }
        }
        """
        let (asked, waiting) = try await inTurn(frame, world, "Runtime.callFunctionOn") {
            ["functionDeclaration": .string(function), "executionContextId": $0, "arguments": .array(names.map { ["value": arguments[$0]!] }), "awaitPromise": true, "returnByValue": true, "userGesture": true]
        }.value
        let answer: JSHostValue
        do { answer = try await waiting.value() } catch { throw asked.isGone || isClosed || "\(error)".contains("ontext") ? Web.gone : error }
        if let wrong = answer["exceptionDetails"] {
            throw JSHostError("Error", wrong["exception"]?["description"]?.stringValue?.split(separator: "\n").first.map(String.init) ?? wrong["text"]?.stringValue ?? "the script failed")
        }
        guard let text = answer["result"]?["value"]?.stringValue else { return .null }
        if text.hasPrefix("-") { throw JSHostError("Error", String(text.dropFirst())) }
        return try JSHostValue.parse(String(text.dropFirst()))
    }

    public func run(_ script: String, in world: WebWorld, frame: PageFrame?) {
        _ = inTurn(frame, world, "Runtime.evaluate") { ["expression": .string(script), "contextId": $0, "userGesture": true] }
    }

    /// `Runtime.bindingCalled`: a script posted something.
    private func called(_ given: JSHostValue) {
        guard let (frame, world) = channels[given["name"]?.stringValue ?? ""], let message = given["payload"]?.stringValue.flatMap({ try? JSHostValue.parse($0) }),
              let name = message["to"]?.stringValue, let number = message["number"]?.intValue else { return }
        let at = message["at"]?.stringValue.flatMap(URL.init(string:)), host = message["origin"]?.stringValue.flatMap(URL.init(string:))?.host ?? ""
        let from = PageFrame(isMain: frame.id == mainFrame, url: at, host: host, handle: frame)
        shared.heard(name, in: world, message["body"] ?? .null, from: self, from) { [weak self] value, error in
            let words = value.map { "\($0), null" } ?? "null, \(JSHostValue.string(error).jsonString)"
            self?.run("globalThis[\(JSHostValue.string(WebView2Content.key).jsonString)].answer(\(number), \(words))", in: world, frame: from)
        }
    }

    // MARK: What it says of itself

    private func tell<Value: Equatable>(_ path: ReferenceWritableKeyPath<WebView2Page, Value>, _ value: Value, _ change: PageChange) {
        guard self[keyPath: path] != value else { return }
        self[keyPath: path] = value
        delegate?.page(self, changed: change)
    }

    /// What the app asked for last: the only pages of the app's own scheme that nobody has to allow.
    private var asked = ""
    /// The navigation that is on its way was told of; the document it brings is there.
    private var hasStarted = false, hasCommitted = false

    private func coming(to url: URL?) {
        if let url { tell(\.url, url, .url) }
        tell(\.isLoading, true, .loading)
        guard !hasStarted else { return }
        (hasStarted, hasCommitted) = (true, false)
        tell(\.progress, 0.1, .progress)
        delegate?.pageStarted(self)
    }

    /// Nothing came: the document stays.
    private func stays(_ failure: WebFailure?) {
        hasStarted = false
        tell(\.url, documentURL, .url)
        tell(\.isLoading, false, .loading)
        if let failure { delegate?.page(self, failed: failure) }
    }

    private func navigated(_ event: JSHostValue, _ session: String) {
        guard let given = event["frame"] else { return }
        // (That of a window a page opened is another than the one its web view began with.)
        if session.isEmpty, given["parentId"] == nil, let id = given["id"]?.stringValue { mainFrame = id }
        let isMain = given["id"]?.stringValue == mainFrame
        if isMain { for old in frames.values where old.id != mainFrame { forget(old) } }
        let frame = has(given, session: session)
        guard isMain else { return }
        // The empty document that every web view begins with.
        if documentURL == nil, !hasStarted, asked.isEmpty, given["url"]?.stringValue == "about:blank" { return }
        coming(to: nil)
        documentURL = frame.url
        tell(\.url, frame.url, .url)
        judge(nil)
        if given["url"]?.stringValue != asked { asked = "" }
        hasCommitted = true
        tell(\.progress, 0.5, .progress)
        mayPickFiles()
        delegate?.pageCommitted(self)
        Task { [own] in await own.look() }
    }

    private func finished() {
        guard hasCommitted else { return }
        (hasStarted, hasCommitted) = (false, false)
        tell(\.progress, 1, .progress)
        tell(\.isLoading, false, .loading)
        delegate?.pageFinished(self)
        Task { [own] in await own.look() }
    }

    /// Whether all of it came over HTTPS.
    private var state: String?
    private func judge(_ said: String?) {
        state = said
        tell(\.isSecure, documentURL?.scheme == "https" && (state == nil || state == "secure"), .security)
    }

    private func mayPickFiles() {
        guard isReady, !isClosed else { return }
        let may = delegate?.pageMayPickFiles(self) ?? true
        send("Page.setInterceptFileChooserDialog", ["enabled": .bool(!may), "cancel": true])
    }

    // MARK: Requests

    /// Links that were followed, by frame: the request itself does not say it.
    private var followed: [String: (url: String, how: String)] = [:]
    /// Requests that are to be saved, and what the engine will tell of as downloads.
    private var saving: Set<String> = [], expected: Set<String> = []
    /// Certificates that nobody vouched for, by host and port.
    private var refused: [String: (code: URLError.Code, leaf: Data)] = [:]

    private func paused(_ event: JSHostValue, _ session: String) {
        guard let id = event["requestId"], let request = event["request"], let address = request["url"]?.stringValue, let url = URL(string: address) else {
            return send("Fetch.continueRequest", ["requestId": event["requestId"] ?? .null], in: session)
        }
        if mainFrame.isEmpty, let frame = event["frameId"]?.stringValue { mainFrame = frame }
        let isMain = event["frameId"]?.stringValue == mainFrame
        // interception-job-<request>.<how often it was sent on>
        let job = id.stringValue.map { $0[..<($0.lastIndex(of: ".") ?? $0.endIndex)] }.map(String.init) ?? ""
        let goOn = { [weak self] in self?.send("Fetch.continueRequest", ["requestId": id], in: session) }
        let stop = { [weak self] in self?.send("Fetch.failRequest", ["requestId": id, "errorReason": "Aborted"], in: session) }
        if let reason = event["responseErrorReason"]?.stringValue {
            saving.remove(job)
            guard isMain else { return goOn() ?? () }
            _ = stop()
            let failure = failure(reason, url)
            return hasStarted ? stays(failure) : ()
        }
        if let status = event["responseStatusCode"]?.intValue {
            let given = event["responseHeaders"]?.arrayValue ?? []
            var headers: [String: String] = [:]
            for field in given { if let name = field["name"]?.stringValue?.lowercased(), let value = field["value"]?.stringValue { headers[name] = headers[name].map { $0 + ", " + value } ?? value } }
            if isMain, let code = headers[Crossing.failure].flatMap(Int.init) {
                _ = stop()
                return stays(WebFailure(url: url, message: address, code: URLError.Code(rawValue: code), isProvisional: true))
            }
            if (300..<400).contains(status), headers["location"] != nil { return goOn() ?? () }
            let how = { [weak self] (change: ([JSHostValue]) -> [JSHostValue]) in
                self?.send("Fetch.continueResponse", ["requestId": id, "responseCode": .number(Double(status)), "responseHeaders": .array(change(given))], in: session)
            }
            let save = { [weak self] in
                guard let self else { return }
                expected.insert(address)
                if headers["content-disposition"]?.lowercased().hasPrefix("attachment") == true { _ = goOn() } else {
                    how { $0.filter { $0["name"]?.stringValue?.lowercased() != "content-disposition" } + [["name": "Content-Disposition", "value": "attachment"]] }
                }
                if isMain, hasStarted { stays(WebFailure(url: url, message: address, isProvisional: true, isDownload: true)) }
            }
            if saving.remove(job) != nil { return save() }
            let head = Self.response(url, status, headers)
            Task {
                switch await delegate?.page(self, decide: head) ?? (head.canShow ? .allow : .cancel) {
                case .download: save()
                case .cancel:
                    _ = stop()
                    if isMain, hasStarted { stays(WebFailure(url: url, message: address, isProvisional: true, isDownload: true)) }
                case .allow:
                    // It is shown, whatever the server would like.
                    if head.canShow, headers["content-disposition"] != nil { how { $0.filter { $0["name"]?.stringValue?.lowercased() != "content-disposition" } } } else {
                        if !head.canShow { expected.insert(address) }
                        _ = goOn()
                    }
                    if isMain, hasStarted, !head.canShow || status == 204 || status == 205 { stays(WebFailure(url: url, message: address, isProvisional: true, isDownload: true)) }
                }
            }
            return
        }
        var asks = URLRequest(url: url)
        asks.httpMethod = request["method"]?.stringValue ?? "GET"
        asks.httpBody = request["postData"]?.stringValue.map { Data($0.utf8) }
        let headers = request["headers"]?.objectValue ?? [:]
        for (name, value) in headers { asks.setValue(value.stringValue, forHTTPHeaderField: name) }
        // What is only to be saved does not ask for a page.
        let isDownload = !headers.keys.contains { $0.lowercased() == "upgrade-insecure-requests" }
        let frame = event["frameId"]?.stringValue ?? "", link = followed.removeValue(forKey: frame)
        let navigation = WebNavigation(request: asks, target: isMain ? .main : .frame, isLink: isDownload || link.map { $0.url == address && $0.how == "anchorClick" } == true, isDownload: isDownload)
        Task {
            switch await delegate?.page(self, decide: navigation) ?? .allowHere {
            case .allow, .allowHere:
                if isDownload {
                    // The app wants to see it.
                    _ = stop()
                    return load(url)
                }
                if isMain { coming(to: url) }
                _ = goOn()
            case .cancel:
                _ = stop()
                if isMain, !isDownload { stays(nil) }
            case .download:
                saving.insert(job)
                _ = goOn()
            }
        }
    }

    private static func response(_ url: URL?, _ status: Int, _ headers: [String: String], name: String? = nil) -> WebResponse {
        let head = PageResponse(url: url, status: status, headers: headers)
        let given = name ?? headers["content-disposition"].flatMap(HTTPResponse.filename(fromContentDisposition:)) ?? url?.lastPathComponent
        return WebResponse(url: url, status: status, headers: headers, type: head.type, name: given.flatMap { $0.isEmpty || $0 == "/" ? nil : $0 }, size: head.length, canShow: head.canShow)
    }

    private func failure(_ reason: String, _ url: URL) -> WebFailure {
        let port = url.port ?? (url.scheme == "https" ? 443 : 80), host = url.host?.lowercased() ?? ""
        if ["Aborted", "Failed"].contains(reason), let (code, leaf) = refused.removeValue(forKey: "\(host):\(port)") { return WebFailure(url: url, message: url.absoluteString, code: code, isProvisional: true, certificate: leaf) }
        let code: URLError.Code? = switch reason {
        case "Aborted": .cancelled
        case "TimedOut": .timedOut
        case "ConnectionRefused", "ConnectionFailed", "AddressUnreachable": .cannotConnectToHost
        case "ConnectionClosed", "ConnectionReset", "ConnectionAborted": .networkConnectionLost
        case "NameNotResolved": .cannotFindHost
        case "InternetDisconnected": .notConnectedToInternet
        // The tunnel did not come about: the crossing knows why.
        default: own.engine.crossing.failure(own.user, host: host, port: port) ?? .cannotConnectToHost
        }
        return WebFailure(url: url, message: url.absoluteString, code: code, isProvisional: true)
    }

    /// `Fetch.authRequired`: the crossing asks who the page is. Of servers that ask nobody hears: their answer is shown.
    private func login(_ event: JSHostValue, _ session: String) {
        let challenge = event["authChallenge"], crossing = own.engine.crossing
        let isOurs = challenge?["source"]?.stringValue == "Proxy" && challenge?["realm"]?.stringValue == crossing.realm
        let answer: JSHostValue = isOurs ? ["response": "ProvideCredentials", "username": .string(crossing.credential.user(uid: own.user)), "password": .string(crossing.credential.secret)] : ["response": "CancelAuth"]
        send("Fetch.continueWithAuth", ["requestId": event["requestId"] ?? .null, "authChallengeResponse": answer], in: session)
    }

    // MARK: What happens

    private func hear(_ event: Web.Event) {
        guard !isClosed else { return event.wait != 0 ? event.answer(false) : () }
        if event.what.hasPrefix("event ") {
            guard let value = try? JSHostValue.parse(event.b) else { return }
            return hear(String(event.what.dropFirst(6)), value, event.a)
        }
        switch event.what {
        case "failed":
            trouble = "WebView2: \(event.a)"
            Web.interrupt(number)
        case "title":
            // A page without one: the engine makes one of its address.
            let address = [url, documentURL].compactMap { $0?.absoluteString }.contains { $0 == event.a || $0.hasSuffix("://" + event.a) }
            tell(\.title, address ? "" : event.a, .title)
        case "history":
            tell(\.canGoBack, event.number & 1 != 0, .history)
            tell(\.canGoForward, event.number & 2 != 0, .history)
        case "window": opens(event)
        case "closes": delegate?.pageClosed(self)
        case "says":
            let from = URL(string: event.b), main = frames[mainFrame]
            let frame = PageFrame(isMain: from?.host == main?.url?.host, url: from, host: from?.host ?? "", handle: main)
            Task {
                // `prompt` has no answer, as in WebKit.
                let yes = await delegate?.page(self, says: event.a, asks: event.number == 1, in: frame) ?? false
                event.answer(yes && event.number != 2)
            }
        case "elsewhere":
            guard let url = URL(string: event.a) else { return }
            Task { _ = await delegate?.page(self, decide: WebNavigation(request: URLRequest(url: url), target: event.b.isEmpty ? .main : .frame, isLink: event.number != 0)) }
        case "died": died(event.number)
        case "download": saves(event)
        case "received": downloads[event.number]?.goesOn(Int64(event.a) ?? 0, Int64(event.b).flatMap { $0 > 0 ? $0 : nil })
        case "saved": downloads.removeValue(forKey: event.number)?.ends(event.a.isEmpty ? nil : JSHostError("Error", "the download was interrupted (\(event.a))"))
        case "own": serve(event)
        case "menu":
            let items = URL(string: event.a).map { delegate?.page(self, menuFor: $0) ?? [] } ?? []
            menu = items
            event.answer(!items.isEmpty, items.map { $0.title.replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\n"))
        case "chosen": if menu.indices.contains(Int(event.number)) { menu[Int(event.number)].run() }
        case "login":
            // What is asked beside documents, before one was.
            let crossing = own.engine.crossing, isOurs = event.b.contains(crossing.realm)
            event.answer(isOurs, isOurs ? crossing.credential.user(uid: own.user) + "\n" + crossing.credential.secret : "")
        case "certificate": judges(event)
        case "key": Self.keyPressed(id, event.a)
        case "cursor": Self.pointerChanged(id, Int(event.number))
        case "focused": Self.takesKeys(id)
        case "unloadable": stays(WebFailure(url: URL(string: event.a), message: event.a, code: .badURL, isProvisional: true))
        default: break
        }
    }

    private var menu: [WebMenuItem] = []

    private func hear(_ name: String, _ event: JSHostValue, _ session: String) {
        switch name {
        case "Fetch.requestPaused": paused(event, session)
        case "Fetch.authRequired": login(event, session)
        case "Runtime.bindingCalled": called(event)
        case "Page.frameNavigated": navigated(event, session)
        case "Page.navigatedWithinDocument":
            guard let id = event["frameId"]?.stringValue, let url = event["url"]?.stringValue.flatMap(URL.init(string:)) else { return }
            frames[id]?.url = url
            guard id == mainFrame else { return }
            documentURL = url
            if !isLoading || hasCommitted { tell(\.url, url, .url) }
        case "Page.frameDetached": if event["reason"]?.stringValue != "swap" { forget(frames[event["frameId"]?.stringValue ?? ""]) }
        case "Page.domContentEventFired": if session.isEmpty, hasCommitted { tell(\.progress, 0.8, .progress) }
        case "Page.loadEventFired": if session.isEmpty { finished() }
        case "Page.frameRequestedNavigation":
            guard let frame = event["frameId"]?.stringValue, let url = event["url"]?.stringValue else { return }
            let where_ = event["disposition"]?.stringValue ?? "currentTab"
            if where_ == "currentTab" { followed[frame] = (url, event["reason"]?.stringValue ?? "") } else { opening = (url, where_, Date()) }
        case "Security.visibleSecurityStateChanged": judge(event["visibleSecurityState"]?["securityState"]?.stringValue)
        case "Target.attachedToTarget":
            guard let new = event["sessionId"]?.stringValue else { return }
            Task {
                await dress(new)
                if let frame = (try? await ask("Page.getFrameTree", in: new))?["frameTree"]?["frame"] { _ = has(frame, session: new) }
                send("Runtime.runIfWaitingForDebugger", in: new)
            }
        case "Target.detachedFromTarget":
            guard let old = event["sessionId"]?.stringValue else { return }
            sessions.remove(old)
            installed[old] = nil
            Web.interrupt(number, session: old)
            for frame in frames.values where frame.session == old { forget(frame) }
        default: break
        }
    }

    /// The process of its pages ended: the next load begins another. (0: all of the plug-in's; 1: this page's. The others are not its end.)
    private func died(_ which: Int64) {
        guard which == 0 || which == 1 else { return }
        for frame in frames.values { forget(frame) }
        for session in sessions where !session.isEmpty { (sessions.remove(session), installed[session] = nil) }
        Web.interrupt(number)
        if which == 0 {
            Web.forget(number)
            indium_web_page_end(number)
            (isReady, sessions, installed) = (false, [], [:])
            own.died()
            begin()
        }
        hasStarted = false
        hasCommitted = false
        tell(\.isLoading, false, .loading)
        delegate?.pageDied(self)
    }

    /// The link that is about to open a window or a tab.
    private var opening: (url: String, how: String, at: Date)?

    private func opens(_ event: Web.Event) {
        guard let url = URL(string: event.a) ?? URL(string: "about:blank") else { return event.answer(false) }
        if let link = opening, link.url == event.a, link.at.timeIntervalSinceNow > -2 {
            // A click with a key: the app is asked as for any link, and opens the tab itself.
            opening = nil
            event.answer(false)
            Task {
                let answer = await delegate?.page(self, decide: WebNavigation(request: URLRequest(url: url), target: .main, isLink: true, opensTab: true, opensInFront: link.how != "newTab"))
                if case .allow? = answer { load(url) } else if case .allowHere? = answer { load(url) }
            }
            return
        }
        var made: WebView2Page?
        let given = delegate?.page(self, opens: WebNavigation(request: URLRequest(url: url), target: .window, isLink: event.number != 0)) {
            let page = WebView2Page(own, options, shared)
            page.begin()
            made = page
            return page
        }
        guard let made, given === made else {
            made?.close()
            return event.answer(false)
        }
        Task {
            await made.ready()
            made.becomes(url)
            event.answer(!made.isClosed && made.trouble == nil, page: made.number)
        }
    }


    /// Its web view gets the window that a page opens: other frames than it had.
    private func becomes(_ url: URL) {
        for frame in frames.values { forget(frame) }
        if url.absoluteString != "about:blank" { mainFrame = "" } else {
            Task {
                guard let frame = (try? await ask("Page.getFrameTree"))?["frameTree"]?["frame"] else { return }
                mainFrame = frame["id"]?.stringValue ?? ""
                if frames[mainFrame] == nil { _ = has(frame, session: "") }
            }
        }
    }

    private func judges(_ event: Web.Event) {
        guard let url = URL(string: event.a), let host = url.host?.lowercased() else { return event.answer(false) }
        let text = event.b.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let leaf = Data(base64Encoded: text) else { return event.answer(false) }
        let port = url.port ?? 443
        if delegate?.page(self, trusts: WebCertificate(host: host, port: port, leaf: leaf)) == true {
            refused["\(host):\(port)"] = nil
            return event.answer(true)
        }
        refused["\(host):\(port)"] = (event.number == 2 ? .serverCertificateHasBadDate : .serverCertificateUntrusted, leaf)
        event.answer(false)
    }

    // MARK: Downloads

    private var downloads: [Int64: WebView2Download] = [:]

    private func saves(_ event: Web.Event) {
        guard let facts = try? JSHostValue.parse(event.a), let address = facts["url"]?.stringValue else { return event.answer(false) }
        let url = URL(string: address), name = facts["path"]?.stringValue?.split(separator: "\\").last.map(String.init)
        var headers: [String: String] = [:]
        if let type = facts["type"]?.stringValue, !type.isEmpty { headers["content-type"] = type }
        if let size = facts["size"]?.stringValue.flatMap(Int64.init), size >= 0 { headers["content-length"] = "\(size)" }
        if let words = facts["disposition"]?.stringValue, !words.isEmpty { headers["content-disposition"] = words }
        var response = Self.response(url, 200, headers, name: name)
        response.canShow = false
        let begin = { [weak self] in
            guard let self, let delegate else { return event.answer(false) }
            let download = WebView2Download(event, response)
            downloads[event.number] = download
            delegate.page(self, began: download)
        }
        if expected.remove(address) != nil { return begin() }
        guard let url else { return event.answer(false) }
        Task {
            if ["blob", "data"].contains(url.scheme ?? "") {
                switch await delegate?.page(self, decide: WebNavigation(request: URLRequest(url: url), target: .main, isLink: true, isDownload: true)) ?? .cancel {
                case .download: return begin()
                case .cancel: break
                case .allow, .allowHere: load(url)
                }
            } else if case .download = await delegate?.page(self, decide: response) ?? .cancel { return begin() }
            event.answer(false)
        }
    }

    // MARK: The plug-in's own pages

    private func serve(_ event: Web.Event) {
        func answer(_ given: PluginHTTPResponse) {
            var head = ""
            for (name, value) in given.headers where !name.contains(where: \.isNewline) && !value.contains(where: \.isNewline) { head += "\(name): \(value)\r\n" }
            given.body.withUnsafeBytes { indium_web_respond(event.wait, Int32(given.status), head, $0.baseAddress, $0.count) }
        }
        guard let facts = try? JSHostValue.parse(event.a), let address = facts["url"]?.stringValue, let url = URL(string: address) else { return answer(PluginHTTPResponse(status: 400)) }
        let headers = (facts["headers"]?.stringValue.flatMap { try? JSHostValue.parse($0) }?.objectValue ?? [:]).compactMapValues(\.stringValue)
        let request = PluginHTTPRequest(method: facts["method"]?.stringValue ?? "GET", path: url.path.isEmpty ? "/" : url.path, query: url.query, headers: headers, body: event.body.isEmpty ? nil : event.body)
        Task {
            // A page that somebody else sends there: that has to be allowed.
            if request.headers["upgrade-insecure-requests"] != nil, address != asked, documentURL?.scheme != url.scheme {
                let isAllowed = switch await delegate?.page(self, decide: WebNavigation(request: URLRequest(url: url), target: .main)) ?? .cancel {
                case .allow, .allowHere: true
                case .cancel, .download: false
                }
                guard isAllowed else { return answer(PluginHTTPResponse(status: 204)) }
            }
            guard let server = options.server else { return answer(PluginHTTPResponse(status: 404)) }
            answer(await server.respond(to: request))
        }
    }

    // MARK: What the app asks

    public func load(_ request: URLRequest) {
        guard let url = request.url, !isClosed else { return }
        asked = url.absoluteString
        hasStarted = false
        tell(\.url, url, .url)
        tell(\.isLoading, true, .loading)
        inLine { [self] in
            guard isReady, trouble == nil else { return stays(WebFailure(url: url, message: trouble ?? "", isProvisional: true)) }
            var head = ""
            for (name, value) in request.allHTTPHeaderFields ?? [:] where !name.contains(where: \.isNewline) && !value.contains(where: \.isNewline) { head += "\(name): \(value)\r\n" }
            (request.httpBody ?? Data()).withUnsafeBytes { indium_web_load(number, url.absoluteString, request.httpMethod ?? "GET", head, $0.baseAddress, $0.count) }
        }
    }

    public func perform(_ action: ProgramPageAction) {
        inLine { [self] in indium_web_do(number, action.rawValue, 0) }
        if action == .stop, isLoading { stays(WebFailure(url: url, message: url?.absoluteString ?? "", code: .cancelled, isProvisional: !hasCommitted)) }
    }

    private static let helper = WebWorld.named("indium")
    private static let media = "[...document.querySelectorAll('video, audio')]"

    public func isPlaying() async -> Bool {
        for frame in frames.values {
            let from = PageFrame(isMain: false, url: nil, host: "", handle: frame)
            if (try? await call("return \(Self.media).some((media) => !media.paused && !media.ended)", [:], in: Self.helper, frame: from))?.boolValue == true { return true }
        }
        return false
    }
    public func pausePlayback() {
        for frame in frames.values { run("\(Self.media).forEach((media) => media.pause())", in: Self.helper, frame: PageFrame(isMain: false, url: nil, host: "", handle: frame)) }
    }

    /// They always do.
    public func runsUnseen() {}
    public func swipesBack(_ on: Bool) {}
    public func hide(size: CGSize?) { inLine { [self] in indium_web_hide(number, Int32(size?.width ?? 0), Int32(size?.height ?? 0)) } }

    // MARK: On screen

    /// What `view(of:)` finds it by.
    public var id: String { "\(number)" }

    /// A HWND that shows a page, for a window; the same one until `leave`. This and the next are for the screens' thread.
    public nonisolated static func view(of id: String) -> UnsafeMutableRawPointer? { Int64(id).flatMap(indium_web_view) }
    /// Its place in the window is gone.
    public nonisolated static func leave(_ id: String) { if let number = Int64(id) { indium_web_view_left(number) } }

    /// Whether keys are for it, or for what else is in its window.
    public nonisolated static func keys(_ id: String, _ on: Bool) { if let number = Int64(id) { indium_web_do(number, "keys", on ? 1 : 0) } }
    /// It has the keys now, whatever had them there.
    public static var takesKeys: @MainActor (_ page: String) -> Void = { _ in }

    /// The mouse is where the page wants another pointer: one of the system's (IDC_...), or 0.
    public static var pointerChanged: @MainActor (_ page: String, _ pointer: Int) -> Void = { _, _ in }

    /// A key was pressed there that is the window's: `newTab`, `closeTab`, `tabBefore`, `tabAfter`.
    public static var keyPressed: @MainActor (_ page: String, _ key: String) -> Void = { _, _ in }

    func killForTests() { send("Page.crash") }
}

// MARK: Downloads

/// What the engine saves itself.
@MainActor
final class WebView2Download: PageDownload {
    let url: URL?
    private let event: Web.Event, response: WebResponse
    private var progress: (@MainActor (Int64, Int64?) -> Void)?
    private var done: (@MainActor (Error?) -> Void)?
    private var isAnswered = false

    init(_ event: Web.Event, _ response: WebResponse) { (self.event, self.response, url) = (event, response, response.url) }

    private func answer(_ file: URL?) {
        guard !isAnswered else { return }
        isAnswered = true
        event.answer(file != nil, file?.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } }?.replacingOccurrences(of: "/", with: "\\") ?? "")
    }

    func cancel() {
        (progress, done) = (nil, nil)
        if isAnswered { indium_web_cancel_download(event.number) } else { answer(nil) }
    }

    func save(to place: @escaping @MainActor (WebResponse) async -> URL?, progress: @escaping @MainActor (Int64, Int64?) -> Void, done: @escaping @MainActor (Error?) -> Void) {
        (self.progress, self.done) = (progress, done)
        Task {
            let file = await place(response)
            answer(file)
            if file == nil { ends(JSHostError("AbortError", "it is not wanted")) }
        }
    }

    func goesOn(_ bytes: Int64, _ total: Int64?) { progress?(bytes, total) }

    func ends(_ error: Error?) {
        let done = done
        (progress, self.done) = (nil, nil)
        done?(error)
    }
}
