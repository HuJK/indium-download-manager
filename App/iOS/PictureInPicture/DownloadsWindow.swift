import AVKit
import DMCore
import os
import SwiftUI

/// The downloads in a Picture in Picture window, over other apps (docs/architecture-next.md, section 12). It needs the
/// "audio" background mode, which the app has for its player (`FilePlayer`).
///
/// The system shows a video, so once a second a picture of the downloads is drawn and handed to it as the next frame.
/// While the window is open the app goes on running in the background, and so do the engines that need that.
@MainActor @Observable
final class DownloadsWindow: NSObject {
    static let opensByItselfKey = "downloadsWindowOpensByItself"
    /// Not on an iPhone simulator.
    static let isSupported = AVPictureInPictureController.isPictureInPictureSupported()
    /// How long the window says what became of the downloads before it closes.
    private static let endingShown: TimeInterval = 10

    /// Settings > PiP Progress (a video's own window has nothing to do with it): it opens when the user leaves the app while something downloads.
    var opensByItself = UserDefaults.standard.bool(forKey: DownloadsWindow.opensByItselfKey) {
        didSet {
            UserDefaults.standard.set(opensByItself, forKey: Self.opensByItselfKey)
            tick()
        }
    }
    /// From the moment it starts to open.
    private(set) var isOpen = false

    @ObservationIgnored private weak var model: AppModel?
    private var shell: MobileShell? { model?.shell as? MobileShell }
    @ObservationIgnored private var controller: AVPictureInPictureController?
    @ObservationIgnored private var picture = PictureView()
    /// Of the "video". The system may ask for it on any thread.
    @ObservationIgnored private nonisolated let timeline = OSAllocatedUnfairLock(initialState: PictureView.live)
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var leaving: NSObjectProtocol?
    /// Ready to open at any moment: the system opens it by itself only then.
    @ObservationIgnored private var isReady = false
    /// The button was tapped, and the window is on its way.
    @ObservationIgnored private var isOpening = false
    /// Opened with the button: it stays when the user comes back to the app.
    @ObservationIgnored private var openedByHand = false
    /// The downloads the window has been about.
    @ObservationIgnored private var covered: Set<UUID> = []
    @ObservationIgnored private var ended: Date?

    func begin(_ model: AppModel) {
        guard Self.isSupported else { return }
        self.model = model
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // The system opens it on the way out: with what is true now, not when it was made ready.
        leaving = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.isReady == true { self?.draw() } }
        }
    }

    // MARK: Opening and closing

    /// The button on the downloads page.
    func open() {
        guard let model, !isOpen, !isOpening, !model.player.isOpen, !RunningDownloads(model.store).isEmpty else { return }
        isOpening = true
        openedByHand = true
        Task {
            prepare()
            draw()
            // The system gets ready only once it has seen the first picture, and turns down a start until it is, without
            // telling: ask again until it opens.
            for _ in 0..<6 {
                try? await Task.sleep(for: .milliseconds(200))
                if isOpen { return }
                controller?.startPictureInPicture()
                try? await Task.sleep(for: .milliseconds(300))
                if isOpen { return }
                // Turned down for good (`stopped()`).
                if !isOpening { break }
            }
            isOpening = false
            openedByHand = false
            model.showBanner(L("Picture in Picture could not be opened"))
        }
    }

    func close() {
        guard isOpen else { return }
        guard UIApplication.shared.applicationState == .background else {
            controller?.stopPictureInPicture()
            return
        }
        // The system pays no attention to a stop while the app is in the background. Without a source the window goes.
        controller?.delegate = nil
        controller?.contentSource = nil
        controller = nil
        stopped()
        // A layer that was in a window that went this way stays black in the next one.
        picture = PictureView()
    }

    /// The app itself shows the downloads again.
    func appEnteredForeground() {
        if isOpen, !openedByHand { close() }
    }

    private func tick() {
        guard let model, Self.isSupported else { return }
        let running = RunningDownloads(model.store)
        guard isOpen else {
            let wanted = opensByItself && model.isInForeground && !running.isEmpty && !model.player.isOpen
            if wanted, !isReady {
                prepare()
                draw()
            } else if !wanted, isReady, !isOpening {
                standDown()
            }
            controller?.canStartPictureInPictureAutomaticallyFromInline = wanted
            return
        }
        shell?.runsOnInBackground()
        if running.isEmpty {
            let since = ended ?? Date()
            ended = since
            if Date().timeIntervalSince(since) >= Self.endingShown { return close() }
        } else {
            ended = nil
        }
        draw()
    }

    private func prepare() {
        guard !isReady, let window = Screens.window else { return }
        do {
            // Mixed with what other apps play: the user's music goes on. Nothing is played here.
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: .mixWithOthers)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            NSLog("[pip] no audio session: \(error)")
            return
        }
        // Behind everything, in the window itself: also there while a plug-in's screen covers the app's.
        picture.frame = CGRect(origin: CGPoint(x: window.bounds.midX - DownloadsWindowView.size.width / 2, y: window.bounds.midY - DownloadsWindowView.size.height / 2),
                               size: DownloadsWindowView.size)
        window.insertSubview(picture, at: 0)
        if controller == nil {
            let made = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: picture.display, playbackDelegate: self))
            made.delegate = self
            // No buttons to skip: there is nothing to skip.
            made.requiresLinearPlayback = true
            made.canStartPictureInPictureAutomaticallyFromInline = false
            controller = made
        }
        isReady = true
    }

    private func standDown() {
        isReady = false
        covered = []
        ended = nil
        picture.removeFromSuperview()
        if model?.player.isOpen != true { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }

    // MARK: The picture

    private func draw() {
        let content = content()
        picture.show(DownloadsWindowView(content: content))
        let progress = content.outcome == nil ? content.fraction : 1
        if let progress { picture.setClock(to: progress) }
        timeline.withLock { $0 = progress == nil ? PictureView.live : PictureView.whole }
        controller?.invalidatePlaybackState()
    }

    private func content() -> DownloadsWindowContent {
        guard let model else { return DownloadsWindowContent() }
        let running = RunningDownloads(model.store)
        covered.formUnion(running.covered)
        var content = DownloadsWindowContent()
        guard !running.isEmpty else {
            let tasks = covered.compactMap(model.store.task)
            let state = TaskTotals(tasks).state
            content.outcome = state
            let about = tasks.filter { $0.state == state }
            content.outcomeTitle = about.count > 1 ? L("\(count: about.count) downloads") : about.first?.title ?? ""
            return content
        }
        content.active = running.tasks.count
        content.waiting = running.waiting
        let rates = running.tasks.compactMap(model.downloadRate(of:))
        content.fraction = TaskTotals(running.tasks).fractionCompleted
        if !rates.isEmpty { content.rate = "\u{2193} " + Bytes.rate(Int(rates.reduce(0, +))) }
        content.rows = running.tasks.prefix(DownloadsWindowContent.maxRows).map { task in
            let totals = TaskTotals([task])
            let received = Bytes.string(totals.receivedBytes)
            return .init(id: task.id, title: task.title,
                         size: totals.expectedBytes.map { "\(received) / \(Bytes.string($0))" } ?? received,
                         fraction: totals.fractionCompleted,
                         rate: running.tasks.count == 1 ? model.rateText([task]) : nil)
        }
        return content
    }

    // MARK: What the system says

    private func began() {
        isOpening = false
        isOpen = true
        ended = nil
        shell?.backgroundRunningChanged()
    }

    private func stopped() {
        isOpening = false
        isOpen = false
        openedByHand = false
        standDown()
        shell?.backgroundRunningChanged()
    }
}

extension DownloadsWindow: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { began() }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        NSLog("[pip] did not open: \(error)")
        MainActor.assumeIsolated { stopped() }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { stopped() }
    }

    /// The window's button back to the app.
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated { shell?.selectedTab = .downloads }
        done(true)
    }
}

extension DownloadsWindow: AVPictureInPictureSampleBufferPlaybackDelegate {
    /// The system always shows a pause button. It is not for the downloads: some cannot go on after a pause, and it is
    /// easily hit by accident. It goes back to "playing".
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        Task { @MainActor in self.controller?.invalidatePlaybackState() }
    }

    /// The bar of the system's own controls shows the time; here it stands for how much is downloaded.
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        timeline.withLock { $0 }
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { false }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {
        Task { @MainActor in
            picture.scale = CGFloat(size.width) / DownloadsWindowView.size.width
            if isOpen { draw() }
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval interval: CMTime, completion: @escaping () -> Void) {
        completion()
    }
}

/// The view the window grows out of. Its layer takes video frames; a frame here is a SwiftUI view, drawn without the
/// graphics processor, which an app may not use in the background.
private final class PictureView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    /// Pixels per point, so that the picture is as sharp as the window is large.
    var scale: CGFloat = 3 {
        didSet { scale = min(5, max(2, (scale * 2).rounded(.up) / 2)) }
    }

    private let clock = try? CMTimebase(sourceClock: .hostTimeClock)
    /// How long the "video" is. Long, because its clock runs on between two pictures.
    private nonisolated static let length = CMTime(seconds: 10_000, preferredTimescale: 600)
    nonisolated static let whole = CMTimeRange(start: .zero, duration: length)
    /// Without an end, for downloads of an unknown size.
    nonisolated static let live = CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)

    func setClock(to progress: Double) {
        // Not quite the end: a video at its end has stopped.
        try? clock?.setTime(CMTimeMultiplyByFloat64(Self.length, multiplier: min(0.999, max(0, progress))))
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        display.videoGravity = .resizeAspect
        // Always playing, as far as the system can tell.
        try? clock?.setTime(.zero)
        try? clock?.setRate(1)
        display.controlTimebase = clock
    }

    required init?(coder: NSCoder) { nil }

    func show(_ view: some View) {
        guard let frame = frame(of: view) else { return }
        let renderer = display.sampleBufferRenderer
        // iOS drops the decoder of an app in the background; the next frame starts afresh.
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(frame)
    }

    private func frame(of view: some View) -> CMSampleBuffer? {
        var buffer: CVPixelBuffer?
        let renderer = ImageRenderer(content: view)
        renderer.render(rasterizationScale: scale) { size, draw in
            let width = Int(size.width * scale), height = Int(size.height * scale)
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
            guard let buffer, let colors = CGColorSpace(name: CGColorSpace.sRGB) else { return }
            CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, colors, .shouldPropagate)
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let canvas = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: colors,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
            canvas.scaleBy(x: scale, y: scale)
            draw(canvas)
        }
        guard let buffer, let format = try? CMVideoFormatDescription(imageBuffer: buffer) else { return nil }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClock.hostTimeClock.time, decodeTimeStamp: .invalid)
        guard let sample = try? CMSampleBuffer(imageBuffer: buffer, formatDescription: format, sampleTiming: timing) else { return nil }
        sample.sampleAttachments[0][.displayImmediately] = true
        return sample
    }
}
