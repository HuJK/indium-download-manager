import AVKit
import DMCore
import DMMedia
import MediaPlayer
import Observation

/// Plays the files of a task, one after another in the order of its list, also while they download (user decision
/// 2026-12-24): what plays is fetched first, the next one second. Which engine brings a file is nothing to the player: it
/// asks what can be read. The system's own player, with Picture in Picture.
@MainActor @Observable
final class FilePlayer: NSObject {
    private struct Entry: Equatable { var id: String, name: String, task: UUID, entry: UUID }

    /// From the tap on Play until the player is closed.
    private(set) var isOpen = false
    /// Something plays, on the screen, in the small window or as sound alone: the app runs on in the background, and so do
    /// the engines that need that.
    private(set) var keepsRunning = false

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private let player: AVPlayer = DraggedPlayer()
    @ObservationIgnored private var controller: AVPlayerViewController?
    @ObservationIgnored private var owner: UUID?
    @ObservationIgnored private var current: Entry?
    /// The last the engines were told: this file, and the next.
    @ObservationIgnored private var wanted: [Entry] = []
    @ObservationIgnored private var arriving: ArrivingAsset?
    @ObservationIgnored private var stream: (any PlayedStream)?
    private var file: ArrivingFile? {
        guard let model, let current else { return nil }
        return ArrivingFile(model.coordinator, task: current.task, entry: current.entry)
    }
    /// Seconds the player has waited for more.
    @ObservationIgnored private var waited = 0
    /// Between two files: the last picture of the one before stays, or the small window would close.
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var staysPaused = false
    /// The system could not read the file by itself.
    @ObservationIgnored private var needsStream = false
    @ObservationIgnored private var failures = 0
    /// Where it goes on after it was opened again.
    @ObservationIgnored private var position = 0.0
    /// The same on the clock of a film that grows: what is left out of it changes.
    @ObservationIgnored private var filmTime: Double?
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var watch: NSKeyValueObservation?
    @ObservationIgnored private var itemWatch: NSKeyValueObservation?
    @ObservationIgnored private var ended: NSObjectProtocol?
    @ObservationIgnored private var clock: Any?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var inWindow = false
    @ObservationIgnored private var wasShown = false
    @ObservationIgnored private var isBroadcast = false
    @ObservationIgnored private var commands: [(MPRemoteCommand, Any)] = []

    private static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Player", isDirectory: true) }

    // MARK: Opening and closing

    func play(_ item: TaskFiles.Item, of owner: UUID) {
        guard let model, let file = item.file else { return }
        self.owner = owner
        let entry = Entry(id: item.id, name: item.name, task: file.task, entry: file.entry.id)
        model.downloadsWindow.close()
        if !isOpen {
            isOpen = true
            // What an earlier run of the app left.
            try? FileManager.default.removeItem(at: Self.folder)
            listen()
        }
        show(entry)
        present()
    }

    private func present() {
        guard !inWindow, controller?.presentingViewController == nil else { return }
        let controller = controller ?? {
            let made = AVPlayerViewController()
            made.player = player
            made.delegate = self
            made.allowsPictureInPicturePlayback = true
            made.canStartPictureInPictureAutomaticallyFromInline = true
            return made
        }()
        self.controller = controller
        Screens.present(controller) { [weak self] in self?.isOpen == true && self?.inWindow == false }
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        opening?.cancel()
        letGo()
        player.replaceCurrentItem(with: nil)
        (owner, current, wanted, controller) = (nil, nil, [], nil)
        (inWindow, isStarting) = (false, false)
        (watch, itemWatch) = (nil, nil)
        ended.map(NotificationCenter.default.removeObserver)
        clock.map(player.removeTimeObserver)
        (ended, clock) = (nil, nil)
        timer?.invalidate()
        commands.forEach { $0.0.removeTarget($0.1) }
        commands = []
        model?.coordinator.want([])
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        changed()
    }

    /// The file, and what gives it out.
    private func letGo() {
        arriving?.stop()
        arriving = nil
        if let stream { Task { await stream.stop() } }
        stream = nil
    }

    // MARK: One file after another

    /// The one after or before, in the list as it is now: files come, go and are moved while others play.
    private func next(_ step: Int) -> Entry? {
        guard let model, let current, let files = owner.flatMap(model.files)?.all().filter({ $0.id == current.id || model.mayPlay($0) }),
              let index = files.firstIndex(where: { $0.id == current.id }), files.indices.contains(index + step) else { return nil }
        let item = files[index + step]
        return item.file.map { Entry(id: item.id, name: item.name, task: $0.task, entry: $0.entry.id) }
    }

    private func want() {
        let now = [current, next(1)].compactMap { $0 }
        guard now.map(\.id) != wanted.map(\.id) else { return }
        wanted = now
        model?.coordinator.want(now.map { ($0.task, $0.entry) })
        player.actionAtItemEnd = now.count < 2 ? .pause : .none
    }

    private func show(_ entry: Entry) {
        current = entry
        needsStream = MediaKind(entry.name)?.isNative != true
        (failures, position, filmTime, staysPaused, wanted) = (0, 0, nil, false, [])
        open()
    }

    private func open() {
        guard let model, let current, let file else { return }
        opening?.cancel()
        (isStarting, waited) = (true, 0)
        itemWatch = nil
        letGo()
        want()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { NSLog("[player] no audio session: \(error)") }
        if !needsStream, case .here(let url, nil) = model.coordinator.bytes(of: current.entry, in: current.task, at: 0) { return start(AVURLAsset(url: url), isFile: true) }
        if needsStream { player.pause() }
        opening = Task {
            do {
                // Nobody knows how long it becomes: it plays as far as it goes, and on.
                let movie = GrowingMovie(file, from: filmTime)
                if try await file.grows(), let address = try await address(of: movie) {
                    position = await movie.start
                    try Task.checkCancellation()
                    return start(AVURLAsset(url: address), isFile: false)
                }
                try Task.checkCancellation()
                if needsStream {
                    let folder = Self.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    if let address = try await address(of: MediaStream(FileTransport(file), core: FFmpeg(), folder: folder)) { start(AVURLAsset(url: address), isFile: false) }
                } else {
                    let arriving = ArrivingAsset(file, name: current.name)
                    self.arriving = arriving
                    start(arriving.asset, isFile: false)
                }
            } catch {
                guard !Task.isCancelled else { return }
                failed(error)
            }
        }
    }

    /// Where it is, or where the user wants to be: the clock tells nothing while the player waits for that.
    private var place: Double { !isStarting && player.currentItem?.status == .readyToPlay ? player.currentTime().seconds : position }

    /// The same file, at the same place.
    private func openAgain(_ why: String) {
        position = place
        filmTime = (stream as? GrowingMovie)?.time(at: position)
        NSLog("[player] opened again at \(Int(position)): \(why)")
        open()
    }

    /// Nil: it is not for this file.
    private func address(of stream: any PlayedStream) async throws -> URL? {
        self.stream = stream
        do {
            let address = try await stream.open()
            try Task.checkCancellation()
            return address
        } catch is GrowingMovie.Unsuitable {
            await stream.stop()
            self.stream = nil
            return nil
        }
    }

    private func start(_ asset: AVURLAsset, isFile: Bool) {
        let item = AVPlayerItem(asset: asset), title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = ((current?.name ?? "") as NSString).deletingPathExtension as NSString
        title.extendedLanguageTag = "und"
        item.externalMetadata = [title]
        // Another device cannot come to this app for the rest.
        player.allowsExternalPlayback = isFile
        itemWatch = item.observe(\.status) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, item === self.player.currentItem, item.status == .failed else { return }
                self.failed(item.error)
            }
        }
        player.replaceCurrentItem(with: item)
        if stream is GrowingMovie { player.waitsShort() }
        (isStarting, isBroadcast) = (false, false)
        if position > 1 { player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .positiveInfinity) { _ in } }
        if !staysPaused { player.play() }
        staysPaused = false
    }

    private func failed(_ error: Error?) {
        guard isOpen, let model, let current else { return }
        failures += 1
        if !needsStream, !(error is ArrivingFileError) {
            // Its name promised something else, or its codecs are not the system's.
            needsStream = true
        } else if failures > 4 || error is MediaError || error is ArrivingFileError {
            model.showBanner(error?.localizedDescription ?? L("This file can't be played"))
            if let controller, controller.presentingViewController != nil { Screens.dismiss(controller) }
            return close()
        }
        opening = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, self.current == current else { return }
            openAgain(error?.localizedDescription ?? "failed")
        }
    }

    /// The app was suspended: iOS may have taken back the address the pieces come from.
    func socketsMayBeTakenBack() {
        guard isOpen, stream != nil else { return }
        staysPaused = !isStarting && player.timeControlStatus == .paused
        openAgain("suspended")
    }

    // MARK: What the player says

    private func listen() {
        ended = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            nonisolated(unsafe) let item = note.object as? AVPlayerItem
            MainActor.assumeIsolated {
                guard let self, !self.isStarting, item === self.player.currentItem else { return }
                Task {
                    var goesOn = false, failure: Error?
                    if let movie = self.stream as? GrowingMovie { (goesOn, failure) = await (movie.goesOn, movie.failure) }
                    guard !self.isStarting, item === self.player.currentItem, let file = self.file else { return }
                    // It became longer than it said, or its download was paused meanwhile.
                    if goesOn || failure != nil && file.goesOn { return self.openAgain("more") }
                    if let failure { return self.failed(failure) }
                    self.next(1).map(self.show)
                }
            }
        }
        watch = player.observe(\.timeControlStatus) { [weak self] _, _ in Task { @MainActor in self?.changed() } }
        clock = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 1), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isStarting, self.player.currentItem?.status == .readyToPlay, time.seconds > 0 else { return }
                if time.seconds > self.position + 5 { self.failures = 0 }
                self.position = time.seconds
            }
        }
        // Nothing says that the user closed the player.
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        let center = MPRemoteCommandCenter.shared()
        for (command, step) in [(center.nextTrackCommand, 1), (center.previousTrackCommand, -1)] {
            commands.append((command, command.addTarget { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let entry = self.next(step) else { return .noSuchContent }
                    self.show(entry)
                    return .success
                }
            }))
        }
    }

    private func tick() {
        guard isOpen else { return }
        if keepsRunning { model?.runsOnInBackground() }
        want()
        goOnWithNews()
        broadcastEnded()
        if controller?.presentingViewController != nil { wasShown = true } else if wasShown, !inWindow {
            wasShown = false
            close()
        }
    }

    /// It is opened again where the file became another than it was listed as, and where it grew no more for so long that
    /// the system's player stopped asking.
    private func goOnWithNews() {
        guard !isStarting, let movie = stream as? GrowingMovie else { return waited = 0 }
        if player.timeControlStatus == .paused || place < 2 {
            Task {
                guard await movie.looksBack, !isStarting, stream === movie else { return }
                staysPaused = player.timeControlStatus == .paused
                openAgain("looks back")
            }
        }
        guard player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return waited = 0 }
        waited += 1
        Task {
            let ahead = await movie.ahead(of: place), isWhole = await movie.isWhole, isStuck = await movie.isStuck
            guard isStuck || waited > 30 && (isWhole || ahead > 8), waited > 0, !isStarting, stream === movie else { return }
            openAgain(isStuck ? "changed" : "more")
        }
    }

    /// The system's controls do not notice, and show a length that goes on growing: they get the player anew.
    private func broadcastEnded() {
        guard !isStarting, let item = player.currentItem, item.status == .readyToPlay else { return }
        if item.duration.isIndefinite { isBroadcast = true } else if isBroadcast, !inWindow, let controller {
            isBroadcast = false
            controller.player = nil
            controller.player = player
        }
    }

    private func changed() {
        if stream is GrowingMovie { player.waitsShort() }
        let runs = isOpen && (inWindow || isStarting || player.timeControlStatus != .paused)
        guard runs != keepsRunning else { return }
        keepsRunning = runs
        model?.backgroundRunningChanged()
    }
}

/// While the user drags, the system's controls ask for a place only once the one before is reached: where a film is still
/// to come, they would wait at every place the finger went over.
private final class DraggedPlayer: AVPlayer, @unchecked Sendable {
    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime, completionHandler: @escaping (Bool) -> Void) {
        nonisolated(unsafe) var done: ((Bool) -> Void)? = completionHandler
        let lock = NSLock(), say: @Sendable (Bool) -> Void = { reached in
            lock.withLock { () -> ((Bool) -> Void)? in defer { done = nil }; return done }?(reached)
        }
        super.seek(to: time, toleranceBefore: toleranceBefore, toleranceAfter: toleranceAfter, completionHandler: say)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { say(true) }
    }
}

extension FilePlayer: AVPlayerViewControllerDelegate {
    nonisolated func playerViewControllerWillStartPictureInPicture(_ controller: AVPlayerViewController) {
        MainActor.assumeIsolated {
            inWindow = true
            changed()
        }
    }

    nonisolated func playerViewController(_ controller: AVPlayerViewController, failedToStartPictureInPictureWithError error: Error) {
        NSLog("[player] no small window: \(error)")
        MainActor.assumeIsolated {
            inWindow = false
            changed()
        }
    }

    nonisolated func playerViewControllerDidStopPictureInPicture(_ controller: AVPlayerViewController) {
        MainActor.assumeIsolated {
            inWindow = false
            // The window closes by itself when a file of sound alone follows; else the user closed it there.
            if controller.presentingViewController == nil, current.map({ MediaKind($0.name)?.isVideo }) != false { return close() }
            changed()
            present()
        }
    }

    nonisolated func playerViewController(_ controller: AVPlayerViewController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        nonisolated(unsafe) let done = done
        MainActor.assumeIsolated {
            guard isOpen, controller.presentingViewController == nil, let top = Screens.top else { return done(true) }
            top.present(controller, animated: true) { done(true) }
        }
    }
}
