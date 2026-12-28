import CWebKitGTK
import CWebKitSupport
import DMCore
import DMRuntime
import DMWeb
import Foundation
import FoundationNetworking

/// A page's view, on GTK's thread. What happens there is told to `page` on the main actor, in order.
final class PageCore: @unchecked Sendable {
    /// Only on the main actor.
    nonisolated(unsafe) weak var page: WebKitGTKPage?

    /// What the screens call its view by.
    let id = UUID().uuidString
    let profile: ProfileCore
    let content: ContentCore
    private(set) var view: UnsafeMutablePointer<WebKitWebView>!
    /// Where it runs unseen.
    private var hidden: UnsafeMutablePointer<GtkWidget>?
    private var isLaunched = false
    /// The answers of the plug-in's own server.
    private var server: (any PageServer)?
    /// Loads the app asked for: these are the main frame's.
    private var asked: [String] = []
    private var lastRequest: URLRequest?
    /// A load failed: the engine says that it ended, too.
    private var hasFailed = false
    /// Where the document on screen is from; the engine's `uri` is the next one's already.
    private var isProvisional = false
    private var hasMixedContent = false
    /// What an answer made a download of.
    private var downloads: Set<String> = []
    private static var all: [UnsafeMutableRawPointer: PageCore] = [:]

    init(_ profile: ProfileCore, _ content: ContentCore) { (self.profile, self.content) = (profile, content) }

    private func tell(_ what: @escaping @MainActor (WebKitGTKPage) -> Void) {
        Gtk.tell { if let page = self.page { what(page) } }
    }

    // MARK: Its beginning and end

    /// - Parameter scheme: of `options.server`.
    func begin(_ options: BrowserPageOptions, scheme: String?) {
        server = options.server
        if let scheme { profile.serve(scheme) }
        take(indium_web_view(profile.context, content.manager, nil))
        let settings = webkit_web_view_get_settings(view)
        webkit_settings_set_media_playback_requires_user_gesture(settings, options.needsTapToPlay ? 1 : 0)
        webkit_settings_set_enable_developer_extras(settings, options.isInspectable ? 1 : 0)
        // Whether a window opens is the app's to say.
        webkit_settings_set_javascript_can_open_windows_automatically(settings, 1)
        if let agent = options.agent, !agent.isEmpty { webkit_settings_set_user_agent(settings, agent) } else if let suffix = options.agentSuffix, !suffix.isEmpty {
            webkit_settings_set_user_agent(settings, Gtk.string(webkit_settings_get_user_agent(settings)) + " " + suffix)
        }
        if options.size.width > 0, options.size.height > 0 { hide(options.size) }
    }

    /// The view of a window that a page opens.
    private func begin(openedBy opener: PageCore) {
        server = opener.server
        isLaunched = true
        take(indium_web_view(profile.context, content.manager, opener.view))
        webkit_web_view_set_settings(view, webkit_web_view_get_settings(opener.view))
        content.pages.append(self)
    }

    private func take(_ view: UnsafeMutablePointer<WebKitWebView>?) {
        self.view = view
        Self.all[view!] = self
        for (signal, handler) in Self.signals { Gtk.connect(view!, signal, self, handler) }
    }

    func end() {
        guard let view else { return }
        indium_disconnect(view, Unmanaged.passUnretained(self).toOpaque())
        webkit_web_view_stop_loading(view)
        Self.all[view] = nil
        content.pages.removeAll { $0 === self }
        takeOut()
        gtk_widget_destroy(widget)
        Gtk.unref(view)
        (self.view, hidden, server) = (nil, nil, nil)
    }

    /// The web process starts with the first thing that is asked of it, and has to know the worlds and listeners by then.
    private func launch() {
        guard !isLaunched else { return }
        isLaunched = true
        profile.launching = content
        webkit_web_view_send_message_to_page(view, webkit_user_message_new("begin", nil), nil, nil, nil)
        profile.launching = nil
        content.pages.append(self)
    }

    // MARK: Where it is

    var widget: UnsafeMutablePointer<GtkWidget> { UnsafeMutableRawPointer(view).assumingMemoryBound(to: GtkWidget.self) }

    private static func container(_ widget: UnsafeMutablePointer<GtkWidget>) -> UnsafeMutablePointer<GtkContainer> { UnsafeMutableRawPointer(widget).assumingMemoryBound(to: GtkContainer.self) }

    /// From wherever it is.
    private func takeOut() {
        if let parent = gtk_widget_get_parent(widget) { gtk_container_remove(Self.container(parent), widget) }
        if let hidden { gtk_widget_destroy(hidden) }
        hidden = nil
    }

    /// Out of the user's sight, and yet as on screen: a page that nobody has a place for stands still.
    func hide(_ size: CGSize?) {
        guard view != nil else { return }
        let width = gint(size?.width ?? 1280), height = gint(size?.height ?? 800)
        if hidden == nil {
            takeOut()
            hidden = gtk_offscreen_window_new()
            gtk_container_add(Self.container(hidden!), widget)
        } else if size == nil { return }
        gtk_widget_set_size_request(widget, width, height)
        gtk_window_set_default_size(UnsafeMutableRawPointer(hidden!).assumingMemoryBound(to: GtkWindow.self), width, height)
        gtk_widget_show_all(hidden)
    }

    /// The screens' places for views, by page. They outlive the page: whoever draws the window may not know yet that it is gone.
    /// The view is in the last one: a new place may be there before the old one is left.
    private static var frames: [String: [UnsafeMutablePointer<GtkWidget>]] = [:]

    static func show(_ id: String) -> UnsafeMutableRawPointer? {
        guard let core = all.values.first(where: { $0.id == id }), let frame = indium_view_frame() else { return nil }
        core.takeOut()
        gtk_widget_set_size_request(core.widget, -1, -1)
        gtk_container_add(container(frame), core.widget)
        gtk_widget_show(core.widget)
        frames[id, default: []].append(frame)
        return UnsafeMutableRawPointer(frame)
    }

    static func cover(_ id: String, whole: Bool, holes: UnsafeBufferPointer<Float>) {
        if let frame = frames[id]?.last { indium_frame_cover(frame, whole, holes.baseAddress, Int32(holes.count / 5)) }
    }

    /// The pages that keys are not for, by `keys`.
    private static var keyless: Set<String> = []

    static func keys(_ id: String, _ on: Bool) {
        if on { keyless.remove(id) } else { keyless.insert(id) }
        if let frame = frames[id]?.last { indium_frame_keys(frame, on) }
    }

    static func still(_ id: String, _ size: inout Int) -> UnsafeMutableRawPointer? { frames[id]?.last.flatMap { indium_frame_still($0, &size) } }

    static func leave(_ id: String) {
        guard let frame = frames[id]?.first else { return }
        frames[id]!.removeFirst()
        if frames[id]!.isEmpty { (frames[id], _) = (nil, keyless.remove(id)) }
        if let core = all.values.first(where: { $0.id == id }), gtk_widget_get_parent(core.widget) == frame { core.takeOut() }
        gtk_widget_destroy(frame)
        Gtk.unref(frame)
    }

    // MARK: What the app asks

    func load(_ request: URLRequest) {
        guard view != nil, let url = request.url else { return }
        launch()
        lastRequest = request
        asked.append(url.absoluteString)
        let made = webkit_uri_request_new(url.absoluteString)
        if let headers = webkit_uri_request_get_http_headers(made) {
            for (name, value) in request.allHTTPHeaderFields ?? [:] { soup_message_headers_replace(headers, name, value) }
        }
        webkit_web_view_load_request(view, made)
        Gtk.unref(made!)
    }

    func perform(_ action: ProgramPageAction) {
        guard view != nil else { return }
        switch action {
        case .back: webkit_web_view_go_back(view)
        case .forward: webkit_web_view_go_forward(view)
        case .reload: webkit_web_view_reload(view)
        case .stop: webkit_web_view_stop_loading(view)
        }
    }

    func runsUnseen() { if view != nil { indium_run_unseen(webkit_web_view_get_settings(view)) } }
    func swipesBack(_ on: Bool) { if view != nil { webkit_settings_set_enable_back_forward_navigation_gestures(webkit_web_view_get_settings(view), on ? 1 : 0) } }

    /// To the web process.
    func tell(_ name: String, _ values: OpaquePointer?) {
        guard view != nil else { return }
        launch()
        webkit_web_view_send_message_to_page(view, webkit_user_message_new(name, values), nil, nil, nil)
    }

    /// The same, for something that has an answer; nil: the process is gone.
    func ask(_ name: String, _ values: OpaquePointer?, _ answer: @escaping (_ isWell: Bool, OpaquePointer?) -> Void) {
        guard let view else { return answer(false, nil) }
        launch()
        webkit_web_view_send_message_to_page(view, webkit_user_message_new(name, values), nil, Gtk.answered, Gtk.later { result in
            guard let message = webkit_web_view_send_message_to_page_finish(view, result, nil) else { return answer(false, nil) }
            answer(Gtk.string(webkit_user_message_get_name(message)) == "ok", webkit_user_message_get_parameters(message))
            Gtk.unref(message)
        })
    }

    func run(_ script: String, in world: WebWorld, frame: UInt64?) {
        guard view != nil else { return }
        launch()
        content.know(world)
        guard let frame else { return webkit_web_view_evaluate_javascript(view, script, -1, world.name, nil, nil, nil, nil) }
        ask("call", Gtk.values(.number(Int64(bitPattern: frame)), .text(world.name ?? ""), .text("(() => {\n\(script)\n})"), .text("[]"))) { _, _ in }
    }

    /// - Parameter done: what it came to (JSON), or why there is nothing.
    func call(_ body: String, names: [String], values: String, in world: WebWorld, frame: UInt64?, _ done: @escaping (_ value: String?, _ error: String) -> Void) {
        guard let view else { return done(nil, "the page is closed") }
        launch()
        content.know(world)
        let function = "(async function(\(names.joined(separator: ", "))) {\n\(body)\n})"
        if let frame {
            return ask("call", Gtk.values(.number(Int64(bitPattern: frame)), .text(world.name ?? ""), .text(function), .text(values))) { isWell, values in
                let text = values.map { Gtk.string(g_variant_get_string($0, nil)) }
                done(isWell ? text ?? "null" : nil, text ?? "the page is closed")
            }
        }
        // WebKit's own: it counts as something the user did, as on Apple's systems.
        let whole = "return JSON.stringify((await \(function)(...JSON.parse(indiumValues))) ?? null) ?? 'null'"
        var entry: [OpaquePointer?] = [g_variant_new_dict_entry(g_variant_new_string("indiumValues"), g_variant_new_variant(g_variant_new_string(values)))]
        let arguments = g_variant_new_array(nil, &entry, 1)
        webkit_web_view_call_async_javascript_function(view, whole, -1, arguments, world.name, nil, nil, Gtk.answered, Gtk.later { result in
            var error: UnsafeMutablePointer<GError>?
            guard let value = webkit_web_view_call_async_javascript_function_finish(view, result, &error) else {
                let why = Gtk.string(error?.pointee.message)
                g_clear_error(&error)
                return done(nil, why)
            }
            let text = jsc_value_to_string(value)
            done(Gtk.string(text), "")
            g_free(text)
            Gtk.unref(value)
        })
    }

    // MARK: What the view says

    private static func core(_ data: gpointer) -> PageCore { Unmanaged<PageCore>.fromOpaque(data).takeUnretainedValue() }
    private typealias View = UnsafeMutablePointer<WebKitWebView>

    private static let signals: [(String, Gtk.Handler)] = {
        let property: @convention(c) (View, OpaquePointer, gpointer) -> Void = { _, spec, data in PageCore.core(data).changed(Gtk.string(g_param_spec_get_name(UnsafeMutablePointer(spec)))) }
        let load: @convention(c) (View, WebKitLoadEvent, gpointer) -> Void = { _, event, data in PageCore.core(data).loads(event) }
        let failed: @convention(c) (View, WebKitLoadEvent, UnsafePointer<CChar>?, UnsafeMutablePointer<GError>, gpointer) -> gboolean = { _, event, address, error, data in
            PageCore.core(data).fails(event, Gtk.string(address), error)
            return 1 // no page of the engine's own
        }
        let distrusts: @convention(c) (View, UnsafePointer<CChar>?, UnsafeMutablePointer<GTlsCertificate>, GTlsCertificateFlags, gpointer) -> gboolean = { _, address, certificate, errors, data in
            PageCore.core(data).distrusts(Gtk.string(address), certificate, errors)
            return 1
        }
        let decides: @convention(c) (View, UnsafeMutablePointer<WebKitPolicyDecision>, WebKitPolicyDecisionType, gpointer) -> gboolean = { _, decision, type, data in
            PageCore.core(data).decides(decision, type)
            return 1
        }
        let creates: @convention(c) (View, OpaquePointer, gpointer) -> UnsafeMutablePointer<GtkWidget>? = { _, action, data in PageCore.core(data).opens(action) }
        let closes: @convention(c) (View, gpointer) -> Void = { _, data in PageCore.core(data).tell { page in page.delegate?.pageClosed(page) } }
        let died: @convention(c) (View, WebKitWebProcessTerminationReason, gpointer) -> Void = { _, _, data in PageCore.core(data).died() }
        let message: @convention(c) (View, UnsafeMutablePointer<WebKitUserMessage>, gpointer) -> gboolean = { _, message, data in PageCore.core(data).hears(message) }
        let dialog: @convention(c) (View, OpaquePointer, gpointer) -> gboolean = { _, dialog, data in PageCore.core(data).says(dialog) }
        let menu: @convention(c) (View, UnsafeMutablePointer<WebKitContextMenu>, OpaquePointer?, UnsafeMutablePointer<WebKitHitTestResult>, gpointer) -> gboolean = { _, menu, _, hit, data in
            PageCore.core(data).fill(menu, hit)
            return 0
        }
        let files: @convention(c) (View, UnsafeMutablePointer<WebKitFileChooserRequest>, gpointer) -> gboolean = { _, request, data in
            let core = PageCore.core(data)
            guard !Gtk.ask({ core.page.map { $0.delegate?.pageMayPickFiles($0) ?? true } ?? false }) else { return 0 }
            webkit_file_chooser_request_cancel(request)
            return 1
        }
        let permission: @convention(c) (View, UnsafeMutableRawPointer, gpointer) -> gboolean = { _, request, _ in
            webkit_permission_request_deny(OpaquePointer(request))
            return 1
        }
        let authenticate: @convention(c) (View, UnsafeMutablePointer<WebKitAuthenticationRequest>, gpointer) -> gboolean = { _, request, _ in
            // As without anybody to ask: the page shows what the server says to that.
            if webkit_authentication_request_is_for_proxy(request) != 0 { webkit_authentication_request_cancel(request) } else { webkit_authentication_request_authenticate(request, nil) }
            return 1
        }
        let mixed: @convention(c) (View, WebKitInsecureContentEvent, gpointer) -> Void = { _, _, data in
            let core = PageCore.core(data)
            core.hasMixedContent = true
            core.tellSecurity()
        }
        let pressed: @convention(c) (View, gpointer, gpointer) -> gboolean = { _, _, data in
            let core = PageCore.core(data)
            if keyless.contains(core.id) { core.tell { page in WebKitGTKPage.takesKeys?(page.id) } }
            return 0
        }
        return [
            ("button-press-event", unsafeBitCast(pressed, to: Gtk.Handler.self)),
            ("notify::uri", unsafeBitCast(property, to: Gtk.Handler.self)), ("notify::title", unsafeBitCast(property, to: Gtk.Handler.self)),
            ("notify::is-loading", unsafeBitCast(property, to: Gtk.Handler.self)), ("notify::estimated-load-progress", unsafeBitCast(property, to: Gtk.Handler.self)),
            ("load-changed", unsafeBitCast(load, to: Gtk.Handler.self)), ("load-failed", unsafeBitCast(failed, to: Gtk.Handler.self)),
            ("load-failed-with-tls-errors", unsafeBitCast(distrusts, to: Gtk.Handler.self)), ("decide-policy", unsafeBitCast(decides, to: Gtk.Handler.self)),
            ("create", unsafeBitCast(creates, to: Gtk.Handler.self)), ("close", unsafeBitCast(closes, to: Gtk.Handler.self)),
            ("web-process-terminated", unsafeBitCast(died, to: Gtk.Handler.self)), ("user-message-received", unsafeBitCast(message, to: Gtk.Handler.self)),
            ("script-dialog", unsafeBitCast(dialog, to: Gtk.Handler.self)), ("context-menu", unsafeBitCast(menu, to: Gtk.Handler.self)),
            ("run-file-chooser", unsafeBitCast(files, to: Gtk.Handler.self)), ("permission-request", unsafeBitCast(permission, to: Gtk.Handler.self)),
            ("authenticate", unsafeBitCast(authenticate, to: Gtk.Handler.self)), ("insecure-content-detected", unsafeBitCast(mixed, to: Gtk.Handler.self)),
        ]
    }()

    private var address: URL? { webkit_web_view_get_uri(view).flatMap { URL(string: String(cString: $0)) } }

    private func changed(_ property: String) {
        switch property {
        case "uri":
            let address = address, isHere = !isProvisional
            tell { page in page.set(address, isDocument: isHere) }
            tellHistory()
        case "title":
            let title = Gtk.string(webkit_web_view_get_title(view))
            tell { $0.set(title: title) }
        case "is-loading":
            let isLoading = webkit_web_view_is_loading(view) != 0
            tell { $0.set(isLoading: isLoading) }
        default:
            let progress = webkit_web_view_get_estimated_load_progress(view)
            tell { $0.set(progress: progress) }
        }
    }

    private func tellHistory() {
        let (back, forward) = (webkit_web_view_can_go_back(view) != 0, webkit_web_view_can_go_forward(view) != 0)
        tell { $0.set(canGoBack: back, canGoForward: forward) }
    }

    private func tellSecurity() {
        let isSecure = address?.scheme == "https" && !hasMixedContent
        tell { $0.set(isSecure: isSecure) }
    }

    private func loads(_ event: WebKitLoadEvent) {
        switch event {
        case WEBKIT_LOAD_STARTED:
            (hasFailed, isProvisional) = (false, true)
            tell { page in page.delegate?.pageStarted(page) }
        case WEBKIT_LOAD_COMMITTED:
            (isProvisional, hasMixedContent) = (false, false)
            let address = address
            tell { page in page.set(address, isDocument: true) }
            tellHistory()
            tellSecurity()
            tell { page in page.delegate?.pageCommitted(page) }
        case WEBKIT_LOAD_FINISHED:
            isProvisional = false
            tellHistory()
            if !hasFailed { tell { page in page.delegate?.pageFinished(page) } }
        default: break
        }
    }

    private func fail(_ failure: WebFailure) {
        hasFailed = true
        if failure.isProvisional { isProvisional = false }
        tell { page in page.delegate?.page(page, failed: failure) }
    }

    private func fails(_ event: WebKitLoadEvent, _ address: String, _ error: UnsafeMutablePointer<GError>) {
        let domain = Gtk.string(g_quark_to_string(error.pointee.domain)), code = Int(error.pointee.code)
        fail(WebFailure(url: URL(string: address), message: Gtk.string(error.pointee.message), code: Self.code(domain, code),
                        isProvisional: event != WEBKIT_LOAD_COMMITTED && event != WEBKIT_LOAD_FINISHED,
                        isDownload: domain == "WebKitPolicyError" && code == Int(WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE.rawValue)))
    }

    private static func code(_ domain: String, _ code: Int) -> URLError.Code? {
        func isIO(_ kinds: GIOErrorEnum...) -> Bool { kinds.contains { Int($0.rawValue) == code } }
        switch domain {
        case "g-resolver-error-quark": return .cannotFindHost
        case "g-tls-error-quark": return .secureConnectionFailed
        case "WebKitNetworkError": return code == Int(WEBKIT_NETWORK_ERROR_CANCELLED.rawValue) ? .cancelled : nil
        case "WebKitPolicyError": return code == Int(WEBKIT_POLICY_ERROR_CANNOT_SHOW_URI.rawValue) ? .unsupportedURL : nil
        case "g-io-error-quark":
            if isIO(G_IO_ERROR_CONNECTION_REFUSED, G_IO_ERROR_HOST_UNREACHABLE, G_IO_ERROR_PROXY_FAILED, G_IO_ERROR_PROXY_NOT_ALLOWED) { return .cannotConnectToHost }
            if isIO(G_IO_ERROR_TIMED_OUT) { return .timedOut }
            if isIO(G_IO_ERROR_NETWORK_UNREACHABLE) { return .notConnectedToInternet }
            if isIO(G_IO_ERROR_HOST_NOT_FOUND) { return .cannotFindHost }
            if isIO(G_IO_ERROR_CANCELLED) { return .cancelled }
            return isIO(G_IO_ERROR_CONNECTION_CLOSED, G_IO_ERROR_PARTIAL_INPUT) ? .networkConnectionLost : nil
        default: return nil
        }
    }

    /// The system does not trust a certificate: whether the app does.
    private func distrusts(_ address: String, _ certificate: UnsafeMutablePointer<GTlsCertificate>, _ errors: GTlsCertificateFlags) {
        let url = URL(string: address), host = url?.host ?? "", request = lastRequest
        let der = indium_certificate_der(certificate)
        let leaf = der.map { Data(bytes: $0.pointee.data, count: Int($0.pointee.len)) } ?? Data()
        if let der { g_byte_array_unref(der) }
        func has(_ flag: GTlsCertificateFlags) -> Bool { errors.rawValue & flag.rawValue != 0 }
        let code: URLError.Code = has(G_TLS_CERTIFICATE_EXPIRED) ? .serverCertificateHasBadDate : has(G_TLS_CERTIFICATE_NOT_ACTIVATED) ? .serverCertificateNotYetValid : .serverCertificateUntrusted
        (hasFailed, isProvisional) = (true, false)
        g_object_ref(certificate)
        tell { page in
            let isGood = page.delegate?.page(page, trusts: WebCertificate(host: host, port: url?.port ?? 443, leaf: leaf)) == true
            Gtk.run {
                defer { Gtk.unref(certificate) }
                guard self.view != nil else { return }
                guard isGood else {
                    return self.fail(WebFailure(url: url, message: "The certificate of \(host) is not trusted", code: code, isProvisional: true, certificate: leaf))
                }
                webkit_web_context_allow_tls_certificate_for_host(self.profile.context, certificate, host)
                if let request, request.url?.absoluteString == address { self.load(request) } else if let url { self.load(URLRequest(url: url)) }
            }
        }
    }

    private func died() {
        // The next thing asked starts another process.
        isLaunched = false
        content.pages.removeAll { $0 === self }
        tell { page in page.delegate?.pageDied(page) }
    }

    // MARK: Questions

    private static func headers(_ headers: OpaquePointer?) -> [String: String] {
        final class Box { var found: [String: String] = [:] }
        guard let headers else { return [:] }
        let box = Box()
        soup_message_headers_foreach(headers, { name, value, box in
            Unmanaged<Box>.fromOpaque(box!).takeUnretainedValue().found[String(cString: name!).lowercased(), default: ""] += String(cString: value!)
        }, Unmanaged.passUnretained(box).toOpaque())
        return box.found
    }

    private static func request(_ request: UnsafeMutablePointer<WebKitURIRequest>?) -> URLRequest? {
        guard let request, let url = URL(string: Gtk.string(webkit_uri_request_get_uri(request))) else { return nil }
        var made = URLRequest(url: url)
        if let method = webkit_uri_request_get_http_method(request) { made.httpMethod = String(cString: method) }
        made.allHTTPHeaderFields = headers(webkit_uri_request_get_http_headers(request))
        return made
    }

    private static func navigation(_ action: OpaquePointer?, _ target: WebNavigation.Target) -> WebNavigation? {
        guard let action, let request = request(webkit_navigation_action_get_request(action)) else { return nil }
        var navigation = WebNavigation(request: request, target: target, isLink: webkit_navigation_action_get_navigation_type(action) == WEBKIT_NAVIGATION_TYPE_LINK_CLICKED)
        let keys = webkit_navigation_action_get_modifiers(action)
        // With Control, or the wheel.
        navigation.opensTab = navigation.isLink && (keys & guint(GDK_CONTROL_MASK.rawValue) != 0 || webkit_navigation_action_get_mouse_button(action) == 2)
        navigation.opensInFront = keys & guint(GDK_SHIFT_MASK.rawValue) != 0
        return navigation
    }

    private func decides(_ decision: UnsafeMutablePointer<WebKitPolicyDecision>, _ type: WebKitPolicyDecisionType) {
        g_object_ref(decision)
        if type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE { return decidesResponse(decision) }
        let action = webkit_navigation_policy_decision_get_navigation_action(UnsafeMutableRawPointer(decision).assumingMemoryBound(to: WebKitNavigationPolicyDecision.self))
        guard var navigation = Self.navigation(action, type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION ? .window : .main) else {
            webkit_policy_decision_use(decision)
            return Gtk.unref(decision)
        }
        let address = navigation.request.url!.absoluteString
        // What says whose it is, where the engine says it.
        let kind = navigation.request.value(forHTTPHeaderField: "Sec-Fetch-Dest")
        if navigation.target == .window || kind == "document" { return decide(navigation, decision) }
        if let i = asked.firstIndex(of: address) {
            asked.remove(at: i)
            return decide(navigation, decision)
        }
        if let kind, kind != "document" {
            navigation.target = .frame
            return decide(navigation, decision)
        }
        ask("whose", Gtk.values(.text(address), .text(navigation.request.value(forHTTPHeaderField: "Referer") ?? ""))) { _, values in
            let answer = Gtk.Parts(variant: values)
            if values != nil { (navigation.target, navigation.isDownload) = (answer.flag(0) ? .main : .frame, answer.flag(1)) }
            if answer.flag(2), navigation.target == .frame { self.guessed[address] = navigation }
            self.decide(navigation, decision)
        }
    }

    private func decide(_ navigation: WebNavigation, _ decision: UnsafeMutablePointer<WebKitPolicyDecision>) {
        nonisolated(unsafe) let decision = decision
        let address = navigation.request.url!.absoluteString
        Gtk.tell {
            let page = self.page
            Task { @MainActor in
                let answer = if let page { await page.delegate?.page(page, decide: navigation) ?? .allow } else { WebNavigationAnswer.cancel }
                Gtk.run {
                    switch answer {
                    case .allow, .allowHere:
                        // WebKitGTK makes a download of such a link by itself.
                        if navigation.isDownload { self.refused.insert(address) }
                        webkit_policy_decision_use(decision)
                    case .cancel: webkit_policy_decision_ignore(decision)
                    case .download:
                        self.downloads.insert(address)
                        webkit_policy_decision_download(decision)
                    }
                    Gtk.unref(decision)
                }
            }
        }
    }

    /// Navigations that nothing told whose they are. The answer to one says it, and before the page is seen the app is asked
    /// again if it is the main frame's.
    private var guessed: [String: WebNavigation] = [:]
    /// Links with `download` that the app wants to see instead.
    private var refused: Set<String> = []

    private func decidesResponse(_ decision: UnsafeMutablePointer<WebKitPolicyDecision>) {
        nonisolated(unsafe) let decision = decision
        let response = UnsafeMutableRawPointer(decision).assumingMemoryBound(to: WebKitResponsePolicyDecision.self)
        let head = Self.response(webkit_response_policy_decision_get_response(response), name: nil, canShow: webkit_response_policy_decision_is_mime_type_supported(response) != 0)
        let address = head.url?.absoluteString ?? ""
        var unasked = guessed.removeValue(forKey: address)
        if webkit_response_policy_decision_is_main_frame_main_resource(response) == 0 { unasked = nil }
        unasked?.target = .main
        Gtk.tell { [unasked] in
            let page = self.page
            Task { @MainActor in
                if let unasked, let page, case .cancel? = await page.delegate?.page(page, decide: unasked) {
                    return Gtk.run {
                        webkit_policy_decision_ignore(decision)
                        Gtk.unref(decision)
                    }
                }
                let answer = if let page { await page.delegate?.page(page, decide: head) ?? (head.canShow ? .allow : .cancel) } else { WebResponseAnswer.cancel }
                Gtk.run {
                    switch answer {
                    case .allow: webkit_policy_decision_use(decision)
                    case .cancel: webkit_policy_decision_ignore(decision)
                    case .download:
                        self.downloads.insert(address)
                        webkit_policy_decision_download(decision)
                    }
                    Gtk.unref(decision)
                }
            }
        }
    }

    static func response(_ response: UnsafeMutablePointer<WebKitURIResponse>?, name: String?, canShow: Bool) -> WebResponse {
        guard let response else { return WebResponse(url: nil, name: name, canShow: canShow) }
        let url = URL(string: Gtk.string(webkit_uri_response_get_uri(response))), status = Int(webkit_uri_response_get_status_code(response)), size = webkit_uri_response_get_content_length(response)
        let given = name ?? webkit_uri_response_get_suggested_filename(response).map { String(cString: $0) }
        return WebResponse(url: url, status: status == 0 ? 200 : status, headers: headers(webkit_uri_response_get_http_headers(response)), type: webkit_uri_response_get_mime_type(response).map { String(cString: $0) },
                           name: given.flatMap { $0.isEmpty ? nil : $0 } ?? url?.lastPathComponent, size: size > 0 ? Int64(size) : nil, canShow: canShow)
    }

    // MARK: Windows, dialogs, menus

    private func opens(_ action: OpaquePointer) -> UnsafeMutablePointer<GtkWidget>? {
        guard let navigation = Self.navigation(action, .window) else { return nil }
        // The view has to be made here, before anybody knows whether it is wanted: the thread waits for the answer.
        let core = PageCore(profile, content)
        core.begin(openedBy: self)
        let isWanted = Gtk.ask { () -> Bool in
            guard let page = self.page, let delegate = page.delegate else { return false }
            var made: WebKitGTKPage?
            let taken = delegate.page(page, opens: navigation) {
                let new = made ?? WebKitGTKPage(core, page.shared, page.profile)
                made = new
                return new
            }
            return taken != nil && taken === made
        }
        guard isWanted else {
            core.end()
            return nil
        }
        return core.widget
    }

    /// `alert`, `confirm`; a page that asks before it is left is not asked.
    private func says(_ dialog: OpaquePointer) -> gboolean {
        let type = webkit_script_dialog_get_dialog_type(dialog)
        if type == WEBKIT_SCRIPT_DIALOG_PROMPT { return 1 }
        if type == WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM {
            webkit_script_dialog_confirm_set_confirmed(dialog, 1)
            return 1
        }
        let message = Gtk.string(webkit_script_dialog_get_message(dialog)), asks = type == WEBKIT_SCRIPT_DIALOG_CONFIRM, address = address
        nonisolated(unsafe) let dialog = webkit_script_dialog_ref(dialog)!
        Gtk.tell {
            let page = self.page
            Task { @MainActor in
                // WebKitGTK does not say which frame it is.
                let answer = if let page { await page.delegate?.page(page, says: message, asks: asks, in: PageFrame(isMain: true, url: address, host: address?.host ?? "")) ?? false } else { false }
                Gtk.run {
                    if asks { webkit_script_dialog_confirm_set_confirmed(dialog, answer ? 1 : 0) }
                    webkit_script_dialog_close(dialog)
                    webkit_script_dialog_unref(dialog)
                }
            }
        }
        return 1
    }

    private func fill(_ menu: UnsafeMutablePointer<WebKitContextMenu>, _ hit: UnsafeMutablePointer<WebKitHitTestResult>) {
        guard webkit_hit_test_result_context_is_link(hit) != 0, let link = URL(string: Gtk.string(webkit_hit_test_result_get_link_uri(hit))) else { return }
        let entries = Gtk.ask { self.page.map { $0.delegate?.page($0, menuFor: link) ?? [] } ?? [] }
        guard !entries.isEmpty else { return }
        // The engine's own, which open and save past the app.
        let theirs = [WEBKIT_CONTEXT_MENU_ACTION_OPEN_LINK, WEBKIT_CONTEXT_MENU_ACTION_OPEN_LINK_IN_NEW_WINDOW, WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_LINK_TO_DISK, WEBKIT_CONTEXT_MENU_ACTION_COPY_LINK_TO_CLIPBOARD,
                      WEBKIT_CONTEXT_MENU_ACTION_OPEN_IMAGE_IN_NEW_WINDOW, WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_IMAGE_TO_DISK, WEBKIT_CONTEXT_MENU_ACTION_OPEN_VIDEO_IN_NEW_WINDOW, WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_VIDEO_TO_DISK,
                      WEBKIT_CONTEXT_MENU_ACTION_OPEN_AUDIO_IN_NEW_WINDOW, WEBKIT_CONTEXT_MENU_ACTION_DOWNLOAD_AUDIO_TO_DISK]
        for index in stride(from: Int(webkit_context_menu_get_n_items(menu)) - 1, through: 0, by: -1) {
            guard let item = webkit_context_menu_get_item_at_position(menu, guint(index)) else { continue }
            if theirs.contains(webkit_context_menu_item_get_stock_action(item)) { webkit_context_menu_remove(menu, item) }
        }
        final class Entry {
            let run: @MainActor () -> Void
            init(_ run: @escaping @MainActor () -> Void) { self.run = run }
        }
        if webkit_context_menu_get_n_items(menu) > 0 { webkit_context_menu_prepend(menu, webkit_context_menu_item_new_separator()) }
        for (index, entry) in entries.enumerated() {
            let item = indium_menu_item(entry.title, { data in
                let entry = Unmanaged<Entry>.fromOpaque(data!).takeUnretainedValue()
                Gtk.tell { entry.run() }
            }, Unmanaged.passRetained(Entry(entry.run)).toOpaque(), { Unmanaged<Entry>.fromOpaque($0!).release() })
            webkit_context_menu_insert(menu, item, gint(index))
        }
    }

    // MARK: Messages of scripts

    final class FrameHandle {
        let id: UInt64
        init(_ id: UInt64) { self.id = id }
    }

    private func hears(_ message: UnsafeMutablePointer<WebKitUserMessage>) -> gboolean {
        let kind = Gtk.string(webkit_user_message_get_name(message))
        guard kind == "said" || kind == "asked" else { return 0 }
        let parts = Gtk.Parts(variant: webkit_user_message_get_parameters(message))
        let (world, name, body) = (parts.text(0), parts.text(1), parts.text(2)), isMain = parts.flag(4)
        let frame = PageFrame(isMain: isMain, url: URL(string: parts.text(5)), host: URL(string: parts.text(6))?.host ?? "", handle: isMain ? nil : FrameHandle(UInt64(bitPattern: parts.number(3))))
        nonisolated(unsafe) let waiting = kind == "asked" ? message : nil
        if waiting != nil { g_object_ref(message) }
        func reply(_ value: String?, _ error: String) {
            guard let waiting else { return }
            Gtk.run {
                webkit_user_message_send_reply(waiting, webkit_user_message_new(value == nil ? "error" : "ok", g_variant_new_string(value ?? error)))
                Gtk.unref(waiting)
            }
        }
        Gtk.tell {
            guard let page = self.page else { return reply(nil, "the page is closed") }
            page.shared.heard(name, in: world, body, from: page, frame) { reply($0, $1) }
        }
        return 1
    }

    // MARK: The plug-in's own pages

    static func serve(_ request: UnsafeMutablePointer<WebKitURISchemeRequest>) {
        nonisolated(unsafe) let request = request
        guard let view = webkit_uri_scheme_request_get_web_view(request), let server = all[view]?.server, let url = URL(string: Gtk.string(webkit_uri_scheme_request_get_uri(request))) else {
            let error = g_error_new_literal(g_quark_from_string("indium"), 1, "nobody serves this")
            webkit_uri_scheme_request_finish_error(request, error)
            return g_error_free(error)
        }
        var body: Data?
        if let stream = webkit_uri_scheme_request_get_http_body(request) {
            var data = Data(), room = [UInt8](repeating: 0, count: 64 << 10)
            while case let count = g_input_stream_read(stream, &room, gsize(room.count), nil, nil), count > 0 { data.append(contentsOf: room.prefix(Int(count))) }
            Gtk.unref(stream)
            body = data
        }
        let asked = PluginHTTPRequest(method: Gtk.string(webkit_uri_scheme_request_get_http_method(request)), path: url.path, query: url.query, headers: headers(webkit_uri_scheme_request_get_http_headers(request)), body: body)
        g_object_ref(request)
        Gtk.tell {
            Task { @MainActor in
                let answer = await server.respond(to: asked)
                Gtk.run {
                    let bytes = answer.body.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }, stream = g_memory_input_stream_new_from_bytes(bytes)
                    let response = webkit_uri_scheme_response_new(stream, gint64(answer.body.count))
                    webkit_uri_scheme_response_set_status(response, guint(answer.status), nil)
                    if let type = answer.headers["content-type"] { webkit_uri_scheme_response_set_content_type(response, type) }
                    let headers = soup_message_headers_new(SOUP_MESSAGE_HEADERS_RESPONSE)
                    for (name, value) in answer.headers { soup_message_headers_append(headers, name, value) }
                    webkit_uri_scheme_response_set_http_headers(response, headers)
                    webkit_uri_scheme_request_finish_with_response(request, response)
                    g_bytes_unref(bytes)
                    if let response { Gtk.unref(response) }
                    if let stream { Gtk.unref(stream) }
                    Gtk.unref(request)
                }
            }
        }
    }

    // MARK: Downloads

    static func began(_ download: UnsafeMutablePointer<WebKitDownload>) {
        let address = Gtk.string(webkit_uri_request_get_uri(webkit_download_get_request(download)))
        guard let view = webkit_download_get_web_view(download), let core = all[view] else { return webkit_download_cancel(download) }
        // The app wants to see it.
        if core.refused.remove(address) != nil {
            webkit_download_cancel(download)
            return webkit_web_view_load_uri(core.view, address)
        }
        core.downloads.remove(address)
        let made = DownloadCore(download)
        Gtk.tell {
            let download = WebKitGTKDownload(made)
            if let page = core.page, let delegate = page.delegate { delegate.page(page, began: download) } else { download.cancel() }
        }
    }
}
