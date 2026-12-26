import DMCore
import Foundation

/// What keeps the downloads going while the app is not on screen, and shows them: a notification of the system's
/// (`Background.kt`). Android stops an app that is away unless it has one.
@MainActor
final class Surroundings: MobileSurroundings, BackgroundPermitProvider {
    private let coordinator: TaskCoordinator
    private weak var model: AppModel?
    /// The notification is there.
    private(set) var isActive = false
    private var ticker: Task<Void, Never>?

    init(_ model: AppModel) {
        self.model = model
        coordinator = model.coordinator
        coordinator.backgroundPermits = self
    }

    /// The player has a service of its own (`FilmPlayer.kt`).
    var keepsRunning: Bool { isActive || model?.player.keepsRunning == true }
    var showsDownloads: Bool { isActive }

    /// Something runs from now on. The system wants to be asked while the app is on screen.
    func requestPermit() { check() }

    /// Asked whenever a task changed: the notification comes with the first download, and goes with the last.
    func check() {
        guard !isActive, ticker == nil, !coordinator.permitWork.isEmpty, model?.isInForeground == true else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled, let self, self.report() { try? await Task.sleep(for: .seconds(1)) }
        }
    }

    /// False: nothing runs any more.
    private func report() -> Bool {
        let work = coordinator.permitWork
        guard !work.isEmpty, let model else {
            end()
            return false
        }
        let progress = TaskTotals.systemProgress(work), isKnown = work.allSatisfy { $0.expectedBytes ?? 0 > 0 }
        Kotlin.ask("background", [
            "title": .string(work.count == 1 ? work[0].title : L("\(count: work.count) tasks")),
            "text": .string(model.rateText(work) ?? Bytes.string(progress.completed)),
            "progress": isKnown ? .number(Double(progress.completed) / Double(progress.total)) : .null,
        ])
        return true
    }

    /// The system let the app run on.
    func began() {
        guard !isActive else { return }
        isActive = true
        (model?.shell as? MobileShell)?.backgroundRunningChanged()
    }

    /// - Parameter bySystem: it, or the user, took the permit back.
    func end(bySystem: Bool = false) {
        ticker?.cancel()
        ticker = nil
        if !bySystem { Kotlin.ask("background", ["title": .null]) }
        guard isActive else { return }
        isActive = false
        (model?.shell as? MobileShell)?.backgroundRunningChanged()
    }

    func appLeft() {}
    func appCameBack() { check() }

    func ask(_ message: String, title: String?, buttons: [(String, Bool)]) async -> Bool {
        let answer = await Kotlin.wait("ask", ["message": .string(message), "title": title.map(JSONValue.string) ?? .null, "buttons": .array(buttons.map { .string($0.0) })])
        guard let index = answer?.numberValue.map({ Int($0) }), buttons.indices.contains(index) else { return false }
        return buttons[index].1
    }

    func makeRoomForPlayer() {}
}
