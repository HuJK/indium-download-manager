import CryptoExtras
import Crypto
import DMCore
#if canImport(DMMedia)
import DMMedia
#endif
import DMRuntime
import DMWeb
import Foundation

// MARK: What is not here yet

#if !canImport(DMMedia)
/// While it is not built (Windows/scripts/build-ffmpeg.sh).
struct NoMedia: MediaCore {
    func run(_ job: MediaJob) async throws -> Data { throw UserFacingError(L("Not supported by this version")) }
}
#endif

struct StreamTools: StreamMediaTools {
    func decryptAES128CBC(_ data: Data, key: Data, iv: Data) throws -> Data {
        try AES._CBC.decrypt(data, using: SymmetricKey(data: key), iv: AES._CBC.IV(ivBytes: iv))
    }
    #if canImport(DMMedia)
    func fragment(_ input: URL, to output: URL) async throws { try await FFmpeg().fragment(input, to: output) }
    #else
    func fragment(_ input: URL, to output: URL) async throws { throw UserFacingError(L("Not supported by this version")) }
    #endif
}

/// Until there is a web engine: plug-ins have their data, and no page loads.
@MainActor
final class NoWebEngine: WebEngine {
    nonisolated static var missing: UserFacingError { UserFacingError(L("Not supported by this version")) }
    private var profiles: [UUID: Profile] = [:]
    nonisolated init() {}

    func profile(_ id: UUID) -> any WebProfile {
        if let known = profiles[id] { return known }
        let new = Profile()
        profiles[id] = new
        return new
    }
    func removeProfile(_ id: UUID) async { profiles[id] = nil }
    func makePage(_ profile: any WebProfile, _ options: BrowserPageOptions) -> any BrowserPage { Page(profile) }

    private final class Profile: WebProfile {
        var route = WebRoute.direct
        func cookies() async -> [HTTPCookie] { [] }
        func setCookie(_ cookie: HTTPCookie) async {}
        func deleteCookie(_ cookie: HTTPCookie) async {}
        func observeCookies(_ changed: @escaping @MainActor () -> Void) -> UUID { UUID() }
        func stopObserving(_ observer: UUID) {}
        func clear() async {}
    }

    private final class Content: WebContent {
        func setScripts(_ scripts: [WebScript]) {}
        func addScript(_ script: WebScript) {}
        func listen(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage) -> Void) {}
        func answer(_ name: String, in world: WebWorld, _ hear: @escaping @MainActor (any BrowserPage, WebMessage, @escaping @MainActor (Any?, String?) -> Void) -> Void) {}
        func silence() {}
    }

    private final class Page: BrowserPage {
        weak var delegate: (any BrowserPageDelegate)?
        let content: any WebContent = Content()
        let profile: any WebProfile
        init(_ profile: any WebProfile) { self.profile = profile }

        var url: URL?
        var documentURL: URL? { nil }
        var title: String { "" }
        var isLoading: Bool { false }
        var progress: Double { 0 }
        var canGoBack: Bool { false }
        var canGoForward: Bool { false }
        var isSecure: Bool { false }

        func load(_ request: URLRequest) {
            url = request.url
            Task { delegate?.page(self, failed: WebFailure(url: url, message: NoWebEngine.missing.localizedDescription, isProvisional: true)) }
        }
        func perform(_ action: ProgramPageAction) {}
        func call(_ body: String, _ arguments: [String: JSHostValue], in world: WebWorld, frame: PageFrame?) async throws -> JSHostValue { throw NoWebEngine.missing }
        func run(_ script: String, in world: WebWorld, frame: PageFrame?) {}
        func isPlaying() async -> Bool { false }
        func pausePlayback() {}
        func runsUnseen() {}
        func swipesBack(_ on: Bool) {}
        func hide(size: CGSize?) {}
        func close() {}
    }
}
