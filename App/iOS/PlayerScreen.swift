import AVKit
import SwiftUI

/// Where the player is seen: over the whole screen, or in the small window (Picture in Picture).
@MainActor
final class PlayerScreen: NSObject {
    private let player: AVPlayer
    private let isWanted: () -> Bool
    private let changed: () -> Void
    private let leftSmallWindow: () -> Void
    private var controller: AVPlayerViewController?
    private(set) var isSmall = false
    var isShown: Bool { controller?.presentingViewController != nil }

    /// - Parameters:
    ///   - isWanted: the player is still open.
    ///   - changed: the small window opened, or could not.
    init(_ player: AVPlayer, isWanted: @escaping () -> Bool, changed: @escaping () -> Void, leftSmallWindow: @escaping () -> Void) {
        (self.player, self.isWanted, self.changed, self.leftSmallWindow) = (player, isWanted, changed, leftSmallWindow)
    }

    func show() {
        guard !isSmall, !isShown else { return }
        let controller = controller ?? {
            let made = AVPlayerViewController()
            made.player = player
            made.delegate = self
            made.allowsPictureInPicturePlayback = true
            made.canStartPictureInPictureAutomaticallyFromInline = true
            return made
        }()
        self.controller = controller
        Screens.present(controller) { [weak self] in self?.isWanted() == true && self?.isSmall == false }
    }

    func close() {
        if let controller, isShown { Screens.dismiss(controller) }
        (controller, isSmall) = (nil, false)
    }

    /// The system's player shows its title.
    func name(_ item: AVPlayerItem, _ name: String) {
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = name as NSString
        title.extendedLanguageTag = "und"
        item.externalMetadata = [title]
    }

    /// The controls get the player anew.
    func renew() {
        controller?.player = nil
        controller?.player = player
    }

    /// The app plays films: also with the phone muted, and on in the background.
    static func hasSound(_ on: Bool) {
        let session = AVAudioSession.sharedInstance()
        guard on else { return (try? session.setActive(false, options: .notifyOthersOnDeactivation)) ?? () }
        do {
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch { NSLog("[player] no audio session: \(error)") }
    }
}

extension PlayerScreen: AVPlayerViewControllerDelegate {
    nonisolated func playerViewControllerWillStartPictureInPicture(_ controller: AVPlayerViewController) {
        MainActor.assumeIsolated {
            isSmall = true
            changed()
        }
    }

    nonisolated func playerViewController(_ controller: AVPlayerViewController, failedToStartPictureInPictureWithError error: Error) {
        NSLog("[player] no small window: \(error)")
        MainActor.assumeIsolated {
            isSmall = false
            changed()
        }
    }

    nonisolated func playerViewControllerDidStopPictureInPicture(_ controller: AVPlayerViewController) {
        MainActor.assumeIsolated {
            isSmall = false
            leftSmallWindow()
        }
    }

    nonisolated func playerViewController(_ controller: AVPlayerViewController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        nonisolated(unsafe) let done = done
        MainActor.assumeIsolated {
            guard isWanted(), controller.presentingViewController == nil, let top = Screens.top else { return done(true) }
            top.present(controller, animated: true) { done(true) }
        }
    }
}
