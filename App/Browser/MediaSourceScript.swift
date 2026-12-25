import Foundation

/// When a page that plays through a media source is asked about (`indium.browser.record`).
enum RecordsMedia: String, Codable {
    case off
    /// As soon as it wants to play: nothing plays before the answer.
    case always
    /// It plays as usual. When a video goes full screen, the task takes over from where it is.
    case fullscreen
}

/// The page's half of MSE recording (`MediaSourceScript.js`): media sources of ours in place of WebKit's. They
/// wait for the user's answer; then they either take the media for the task or stand in front of a real one.
enum MediaSourceScript {
    /// `name`: the message handler, and the page global the app answers through; random, so that pages
    /// cannot look for it.
    static func source(name: String, when: RecordsMedia) -> String {
        text.replacingOccurrences(of: "__NAME__", with: name).replacingOccurrences(of: "__WHEN__", with: when.rawValue)
    }

    private static let text: String = Bundle.main.url(forResource: "MediaSourceScript", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
}
