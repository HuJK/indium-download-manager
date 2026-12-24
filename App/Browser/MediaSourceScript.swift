import Foundation

/// The page's half of MSE recording (`MediaSourceScript.js`): media sources of ours in place of WebKit's. They
/// wait for the user's answer; then they either take the media for the task or stand in front of a real one.
enum MediaSourceScript {
    /// `name`: the message handler, and the page global the app answers through; random, so that pages
    /// cannot look for it.
    static func source(name: String) -> String { text.replacingOccurrences(of: "__NAME__", with: name) }

    private static let text: String = Bundle.main.url(forResource: "MediaSourceScript", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
}
