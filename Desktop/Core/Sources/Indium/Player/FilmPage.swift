#if HAS_WEB
import DMCore
import DMRuntime
import DMWeb
import Foundation
import Observation

/// The film is on a page of the app's own (Player.html), in the web engine: that has the system's codecs, its sound, and a view for any
/// window.
@MainActor @Observable
final class FilmPage: FilmScreen {
    /// What it plays, and in which order.
    @ObservationIgnored weak var player: FilePlayer?
    private(set) var page: (any BrowserPage)?
    private(set) var isFull = false
    /// How often it was asked to come to the front.
    private(set) var calls = 0

    @ObservationIgnored private let web: any WebEngine
    @ObservationIgnored private let server = PlayerPages()
    @ObservationIgnored private var isReady = false
    /// What the page is to be told once it is there.
    @ObservationIgnored private var pending: String?
    /// The page's own data: how loud it was.
    private static let profile = UUID(uuidString: "6B0A3F0E-5C1D-4E57-9D3B-2F7C1A94D001")!

    init(_ web: any WebEngine) { self.web = web }

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("indium-player-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)

    func comeToFront() {
        calls += 1
        guard page == nil else { return }
        let page = web.makePage(web.profile(Self.profile), BrowserPageOptions(server: server))
        page.content.listen("player", in: .page) { [weak self] _, message in
            guard let text = message.body as? String, let said = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return }
            self?.hear(said.objectValue ?? [:])
        }
        (isReady, self.page) = (false, page)
        page.load(URL(string: "\(PlayerPages.scheme)://player/")!)
    }

    /// The one before is seen until then.
    func wait(for film: Film) {}

    func open(_ address: FilmAddress, of film: Film) {
        let film: [String: JSONValue] = ["number": .number(Double(film.number)), "title": .string(film.title), "isSound": .bool(film.isSound),
                                         "url": .string(address.url.absoluteString), "inPieces": .bool(address.inPieces), "at": .number(address.at), "isPaused": .bool(address.isPaused)]
        guard let json = try? JSONEncoder().encode(film) else { return }
        run("player.open(\(String(decoding: json, as: UTF8.self)))")
    }

    /// The keys for that do nothing where there is none.
    func steps(next: Bool, previous: Bool) {}

    func close() {
        page?.content.silence()
        page?.close()
        (page, pending, isFull) = (nil, nil, false)
    }

    func log(_ text: String) { Kotlin.log(text) }

    private func run(_ script: String) {
        if isReady { page?.run(script, in: .page, frame: nil) } else { pending = script }
    }

    private func hear(_ message: [String: JSONValue]) {
        switch message["what"]?.stringValue {
        case "ready":
            isReady = true
            if let pending { run(pending) }
            pending = nil
        case "full": full(message["on"]?.boolValue ?? false)
        default: player?.hear(message)
        }
    }

    // MARK: Its window

    func full(_ on: Bool) {
        isFull = on
        run("player.full(\(on))")
    }

    /// A key the window heard. The page has not, if something else had the focus.
    func key(_ name: String) {
        guard isReady, let word = try? JSONEncoder().encode(name) else { return }
        run("player.pressed(\(String(decoding: word, as: UTF8.self)))")
    }
}

/// The page itself.
@MainActor
final class PlayerPages: PageServer {
    static let scheme = "indium-player"

    func respond(to request: PluginHTTPRequest) async -> PluginHTTPResponse {
        guard request.path == "/" || request.path.isEmpty else { return PluginHTTPResponse(status: 404) }
        let words = (try? JSONEncoder().encode(["none": L("None")])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let page = String(decoding: PackageResources.Player_html, as: UTF8.self).replacingOccurrences(of: "/*WORDS*/{ none: \"None\" }", with: words)
        return PluginHTTPResponse(status: 200, headers: ["content-type": "text/html; charset=utf-8"], body: Data(page.utf8))
    }
}

/// The player's window, for the screens.
struct PlayerScreen: Encodable {
    var title: String
    var view: String?
    var isFull: Bool
    var calls: Int

    @MainActor
    init?(_ film: FilmPage?) {
        guard let film, let player = film.player, player.isOpen else { return nil }
        (title, view, isFull, calls) = (player.title, film.page?.viewID, film.isFull, film.calls)
    }
}
#endif
