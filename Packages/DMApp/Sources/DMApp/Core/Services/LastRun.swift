import DMCore
import Foundation

/// What the user has to know, whatever is on the screen.
struct AppNotice: Identifiable {
    enum What {
        // How the app ended the last time (docs/architecture-next.md, native code that fails).
        /// It was turned off.
        case plugin(InstalledPlugin)
        /// Its tasks were put on hold.
        case engine(String)
        /// It keeps ending: all tasks were put on hold.
        case repeated
        /// Nothing can be written down, and why.
        case unsaved(String)
    }

    let id = UUID()
    let what: What

    var title: String {
        switch what {
        case .plugin(let plugin): L("\"\(plugin.manifest.name)\" Was Turned Off")
        case .engine, .repeated: L("Downloads Were Paused")
        case .unsaved: L("Settings and Progress Can't Be Saved")
        }
    }

    var text: String {
        switch what {
        case .plugin: L("The app closed unexpectedly while it was running.")
        case .engine(let name): L("The app closed unexpectedly while \(name) was running.")
        case .repeated: L("The app closed unexpectedly twice in a row.")
        case .unsaved(let why): why
        }
    }

    /// Besides closing it.
    var action: String? { if case .plugin = what { L("Turn On") } else { nil } }

    @MainActor func act(_ model: AppModel) { if case .plugin(let plugin) = what { model.setEnabled(plugin, true) } }
}

extension AppModel {
    /// Before any engine is there. The tasks that do not go on by themselves.
    static func settle(_ last: RunWatch, _ plugins: PluginRegistry, _ store: TaskStore, _ log: LogFile) -> (notice: AppNotice?, held: Set<UUID>) {
        if let vanished = last.vanished {
            var words = "ended while on the screen, by the system or the user"
            if let date = vanished.shortOfMemory { words += "; memory was short since \(date.formatted(.iso8601))" }
            log.add(LogLine(by: .app, level: .warn, ([words] + vanished.running.map { "running: \($0.engine) \($0.plugin ?? "")" }).joined(separator: "\n")))
        }
        guard let crash = last.crash else { return (nil, []) }
        let line = LogLine(time: crash.date, by: .app, level: .fatal, crash.text)
        log.add(line)
        NSLog("[crash] \(crash.text)")
        var notice: AppNotice?, held: Set<UUID> = []
        switch crash.cause {
        case .plugin(let id):
            guard let plugin = plugins.plugin(id) else { break }
            plugins.log(id, line)
            plugins.setEnabled(id, false)
            notice = AppNotice(what: .plugin(plugin))
        case .engine(let id, let task):
            if plugins.plugin(id) != nil { plugins.log(id, line) }
            held = store.hold { $0.engine.id == id && (task == nil || $0.id == task) }
            if !held.isEmpty { notice = AppNotice(what: .engine(plugins.plugin(id)?.manifest.name ?? id)) }
        case .unknown: break
        }
        if last.isRepeated {
            let more = store.hold { _ in true }
            if !more.isEmpty, notice == nil { notice = AppNotice(what: .repeated) }
            held.formUnion(more)
        }
        return (notice, held)
    }
}
