import AVKit
import SwiftUI

/// Where the player is seen: in a window of its own.
@MainActor
final class PlayerScreen {
    private let player: AVPlayer
    private var screen: AppWindow?
    /// The system's small window is part of the player here: the window stays.
    let isSmall = false
    var isShown: Bool { screen != nil }
    private var title = "" { didSet { screen?.window.title = title } }

    init(_ player: AVPlayer, isWanted: @escaping () -> Bool, changed: @escaping () -> Void, leftSmallWindow: @escaping () -> Void) { self.player = player }

    func show() {
        if let screen { return screen.show() }
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.allowsPictureInPicturePlayback = true
        view.showsFullScreenToggleButton = true
        let screen = AppWindow(title, size: CGSize(width: 960, height: 540), name: "player", view: view) { [weak self] in self?.screen = nil }
        screen.window.backgroundColor = .black
        self.screen = screen
        screen.show()
    }

    func close() {
        let open = screen
        screen = nil
        open?.close()
    }

    func name(_ item: AVPlayerItem, _ name: String) { title = name }

    /// The controls get the player anew.
    func renew() {
        guard let view = screen?.window.contentView as? AVPlayerView else { return }
        view.player = nil
        view.player = player
    }

    /// Nothing to ask for on a Mac.
    static func hasSound(_ on: Bool) {}
}
