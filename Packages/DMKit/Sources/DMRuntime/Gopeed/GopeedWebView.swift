import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `gopeed.runtime.webview` for one runtime: the async ops behind the JS page objects in gopeed.js.
/// Pages belong to the runtime that opened them and close with it, as in Gopeed.
extension GopeedExtensionHost {
    func installWebView(on runtime: JSRuntimeHost, session: GopeedSession, pages: any PluginWebPageProvider, profile: UUID,
                        clock: WaitClock, turn: Turn?) {
        let table = PageTable()
        let network = self.network
        session.onClose { Task { @MainActor in table.closeAll() } }

        runtime.registerAsyncOp("webview.open") { [weak runtime] args, completion in
            let options = PluginWebPageOptions(
                headless: args["headless"]?.boolValue ?? false,
                debug: args["debug"]?.boolValue ?? false,
                title: args["title"]?.stringValue ?? "",
                width: args["width"]?.intValue ?? 0,
                height: args["height"]?.intValue ?? 0,
                userAgent: args["userAgent"]?.stringValue)
            return Self.onMain(completion) {
                guard !table.closed, let runtime else { throw JSHostError("InvalidStateError", "the runtime is closing") }
                guard !options.headless else {
                    let page = pages.openPage(profile: profile, network: network, options: options)
                    table.add(page)
                    return ["page": .string(page.id)]
                }
                // The user's time does not count, from the wait for them until the page is closed.
                let hold = JSHold(runtime)
                clock.hold()
                let resume = { clock.unhold(); hold.end() }
                do { try await turn?(options.title) } catch { resume(); throw error }
                guard !table.closed else { resume(); throw JSHostError("InvalidStateError", "the runtime is closing") }
                let page = pages.openPage(profile: profile, network: network, options: options)
                page.whenClosed(resume)
                table.add(page)
                return ["page": .string(page.id)]
            }
        }

        runtime.registerAsyncOp("webview.page") { args, completion in
            let id = args["page"]?.stringValue ?? ""
            let method = args["method"]?.stringValue ?? ""
            return Self.onMain(completion) {
                let page = try table.page(id)
                return try await Self.call(method, args, on: page, table: table)
            }
        }
    }

    @MainActor
    private static func call(_ method: String, _ args: JSHostValue, on page: any PluginWebPageHandle, table: PageTable) async throws -> JSHostValue {
        switch method {
        case "addInitScript":
            try page.addInitScript(args["script"]?.stringValue ?? "")
        case "goto":
            guard let text = args["url"]?.stringValue, let url = URL(string: text) else {
                throw JSHostError.typeError("invalid URL: \(args["url"]?.stringValue ?? "")")
            }
            let timeout = (args["timeoutMs"]?.doubleValue).flatMap { $0 > 0 ? $0 / 1000 : nil } ?? 30
            let waitUntil = PluginWebPageWaitUntil(rawValue: args["waitUntil"]?.stringValue ?? "load") ?? .load
            try await page.goto(url, timeout: timeout, waitUntil: waitUntil)
        case "execute":
            return .string(try await page.execute(args["expression"]?.stringValue ?? "",
                                                  argumentsJSON: args["args"]?.stringValue ?? "[]"))
        case "getCookies":
            return .array(await page.cookies().map(cookieJSON))
        case "setCookie":
            await page.setCookie(try makeCookie(args["cookie"] ?? .null, page: page))
        case "deleteCookie":
            let cookie = args["cookie"] ?? .null
            guard let name = cookie["name"]?.stringValue, !name.isEmpty else { throw JSHostError.typeError("cookie name is required") }
            await page.deleteCookies(name: name, domain: nonEmpty(cookie["domain"]), path: nonEmpty(cookie["path"]))
        case "clearCookies":
            await page.clearCookies()
        case "close":
            table.remove(page.id)
            page.close(byUser: false)
        case "listen":
            page.startListening()
        case "nextEvent":
            guard let event = await page.nextEvent() else { return .null }
            return ["event": .string(event.name), "data": event.data]
        default:
            throw JSHostError.typeError("unknown webview method: \(method)")
        }
        return .null
    }

    /// Runs `work` on the main actor and reports it; JS cancelling the op cancels the work.
    private static func onMain(_ completion: @escaping JSAsyncCompletion,
                               _ work: @escaping @MainActor () async throws -> JSHostValue) -> (() -> Void) {
        let task = Task { @MainActor in
            do {
                completion(.success(try await work()))
            } catch {
                completion(.failure(error))
            }
        }
        return { task.cancel() }
    }

    // MARK: Cookies

    private static func cookieJSON(_ cookie: HTTPCookie) -> JSHostValue {
        var json: [String: JSHostValue] = [
            "name": .string(cookie.name), "value": .string(cookie.value),
            "domain": .string(cookie.domain), "path": .string(cookie.path),
            "secure": .bool(cookie.isSecure), "httpOnly": .bool(cookie.isHTTPOnly),
        ]
        if let expires = cookie.expiresDate { json["expires"] = .string(ISO8601DateFormatter().string(from: expires)) }
        return .object(json)
    }

    @MainActor
    private static func makeCookie(_ json: JSHostValue, page: any PluginWebPageHandle) throws -> HTTPCookie {
        guard let name = json["name"]?.stringValue, !name.isEmpty else { throw JSHostError.typeError("cookie name is required") }
        guard let domain = nonEmpty(json["domain"]) ?? page.currentURL?.host else {
            throw JSHostError.typeError("cookie domain is required before the page has loaded a URL")
        }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: json["value"]?.stringValue ?? "", .domain: domain,
            .path: nonEmpty(json["path"]) ?? "/",
        ]
        if json["secure"]?.boolValue == true { properties[.secure] = "TRUE" }
        if json["httpOnly"]?.boolValue == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let expires = json["expires"].flatMap(date) { properties[.expires] = expires }
        guard let cookie = HTTPCookie(properties: properties) else { throw JSHostError.typeError("invalid cookie") }
        return cookie
    }

    /// An ISO 8601 string, or a Unix time in seconds (milliseconds when it is that large).
    private static func date(_ value: JSHostValue) -> Date? {
        if let seconds = value.doubleValue, seconds > 0 {
            return Date(timeIntervalSince1970: seconds > 1e11 ? seconds / 1000 : seconds)
        }
        guard let text = value.stringValue, !text.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    private static func nonEmpty(_ value: JSHostValue?) -> String? {
        guard let text = value?.stringValue, !text.isEmpty else { return nil }
        return text
    }
}

/// The pages one runtime opened. Created anywhere, used on the main actor only.
private final class PageTable: @unchecked Sendable {
    private var pages: [String: any PluginWebPageHandle] = [:]
    @MainActor private(set) var closed = false

    @MainActor func add(_ page: any PluginWebPageHandle) { pages[page.id] = page }

    @MainActor func remove(_ id: String) { pages[id] = nil }

    @MainActor func page(_ id: String) throws -> any PluginWebPageHandle {
        guard let page = pages[id] else { throw JSHostError("InvalidStateError", "the webview page is closed") }
        return page
    }

    @MainActor func closeAll() {
        closed = true
        for page in pages.values { page.close(byUser: false) }
        pages.removeAll()
    }
}
