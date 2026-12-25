import Foundation

/// The page's half of MSE recording (`MediaSourceScript.js`): media sources of ours in place of WebKit's. They
/// wait for the user's answer, or stand in front of a real one and keep what it gets; a task takes the media from them.
enum MediaSourceScript {
    /// `name`: the message handler, and the page global the app answers through; random, so that pages
    /// cannot look for it. `asks`: about every media source, before it plays. `keeps`: what the page plays, for a task that
    /// takes over from the middle (`FullscreenHook`).
    static func source(name: String, asks: Bool, keeps: Bool) -> String {
        text.replacingOccurrences(of: "__NAME__", with: name).replacingOccurrences(of: "__ASKS__", with: "\(asks)")
            .replacingOccurrences(of: "__KEEPS__", with: "\(keeps)")
    }

    private static let text: String = Bundle.main.url(forResource: "MediaSourceScript", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
}
