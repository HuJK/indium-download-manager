import DMCore
import Foundation

/// What the screens say of a task, the same on every system and whichever engine it is on.
extension AppModel {
    /// Where the task is, where that is more than its state: the stage of its work, or that it goes on elsewhere.
    private func stage(of task: DownloadTask) -> String? {
        switch task.state {
        case .downloading: return task.stage.flatMap { $0.title.isEmpty ? nil : $0.title }
        case .needsForeground: return task.goesOnElsewhere == true ? L("Goes On Elsewhere") : nil
        default: return nil
        }
    }

    func stateText(of task: DownloadTask) -> String { stage(of: task) ?? task.state.label }

    /// What the engine is doing just now, in its own words.
    func phase(of task: DownloadTask) -> String? { task.state == .downloading ? store.liveProgress[task.id]?.phase.flatMap { $0.isEmpty ? nil : $0 } : nil }

    /// How much there is: bytes of the task or of its stage, else a part of the whole; before there is any, what the engine is at.
    func amountText(of task: DownloadTask) -> String {
        let (received, expected) = task.shownBytes
        guard let received else { return phase(of: task) ?? task.fractionCompleted.map(Self.percent) ?? "" }
        if received == 0, expected == nil, let phase = phase(of: task) { return phase }
        guard let expected else { return Bytes.string(received) }
        return Self.isWhole(task) ? Bytes.string(expected) : "\(Bytes.string(received)) / \(Bytes.string(expected))"
    }

    /// All of it is here.
    private static func isWhole(_ task: DownloadTask) -> Bool { task.state == .completed || task.state == .seeding }

    /// How long its bar is; nil: it has none.
    static func bar(of task: DownloadTask) -> Double? { isWhole(task) ? nil : task.fractionCompleted }

    static func percent(_ part: Double) -> String { part.formatted(.percent.precision(.fractionLength(0))) }

    /// The lines of a task's page that its engine has something to say to.
    func facts(of task: DownloadTask) -> [(title: String, value: String)] {
        var all: [(title: String, value: String)] = []
        if let phase = phase(of: task) { all.append((L("Stage"), phase)) }
        if task.state == .downloading, let up = uploadRate(of: task), up > 0 { all.append((L("Upload Speed"), Bytes.rate(Int(up)))) }
        return all + info(of: task).filter { $0.field.kind != .link }.map { ($0.field.title, $0.field.text($0.value)) }
    }

    /// An engine that has a plug-in is called after it.
    func name(of engine: EngineRef) -> String { plugins.plugin(engine.id)?.manifest.name ?? coordinator.selector.declaration(for: engine.id)?.choiceName ?? engine.displayName }

    /// Who asks the user something, unless that is the app.
    func asker(of prompt: TaskPrompt) -> String? { plugins.plugin(prompt.plugin).map { L("Asked by the plug-in \"\($0.manifest.name)\"") } }

    /// What there is to copy and to share.
    func links(of task: DownloadTask) -> [(title: String, link: String)] { info(of: task).filter { $0.field.kind == .link }.map { ($0.field.title, $0.value.displayString) } }
}

extension TaskState {
    var label: String {
        switch self {
        case .queued: L("Queued")
        case .downloading: L("Downloading")
        case .paused: L("Paused")
        case .needsForeground: L("Paused - Needs the App Open")
        case .seeding: L("Seeding")
        case .completed: L("Done")
        case .failed: L("Failed")
        case .needsUser: L("Needs You")
        }
    }
}
