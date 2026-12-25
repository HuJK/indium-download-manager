import DMCore
import Foundation
import MetricKit
import UIKit

/// What the app does about how it ended the last time (docs/architecture-next.md, native code that fails).
struct CrashNotice: Identifiable {
    enum What {
        /// It was turned off.
        case plugin(InstalledPlugin)
        /// Its tasks were put on hold.
        case engine(String)
        /// It keeps ending: all tasks were put on hold.
        case repeated
    }

    let id = UUID()
    let what: What
}

extension AppModel {
    /// Before any engine is there. The tasks that do not go on by themselves.
    static func settle(_ last: RunWatch, _ plugins: PluginRegistry, _ store: TaskStore, _ log: LogFile) -> (notice: CrashNotice?, held: Set<UUID>) {
        if let vanished = last.vanished {
            var words = "ended while on the screen, by the system or the user"
            if let date = vanished.shortOfMemory { words += "; memory was short since \(date.formatted(.iso8601))" }
            log.add(LogLine(by: .app, level: .warn, ([words] + vanished.running.map { "running: \($0.engine) \($0.plugin ?? "")" }).joined(separator: "\n")))
        }
        guard let crash = last.crash else { return (nil, []) }
        let line = LogLine(time: crash.date, by: .app, level: .fatal, crash.text)
        log.add(line)
        NSLog("[crash] \(crash.text)")
        var notice: CrashNotice?, held: Set<UUID> = []
        switch crash.cause {
        case .plugin(let id):
            guard let plugin = plugins.plugin(id) else { break }
            plugins.log(id, line)
            plugins.setEnabled(id, false)
            notice = CrashNotice(what: .plugin(plugin))
        case .engine(let id, let task):
            if plugins.plugin(id) != nil { plugins.log(id, line) }
            held = store.hold { $0.engine.id == id && (task == nil || $0.id == task) }
            if !held.isEmpty { notice = CrashNotice(what: .engine(plugins.plugin(id)?.manifest.name ?? id)) }
        case .unknown: break
        }
        if last.isRepeated {
            let more = store.hold { _ in true }
            if !more.isEmpty, notice == nil { notice = CrashNotice(what: .repeated) }
            held.formUnion(more)
        }
        return (notice, held)
    }

    func watchRun() {
        lastRun.onScreen(true)
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [lastRun] _ in
            MainActor.assumeIsolated { lastRun.memoryIsShort() }
        }
        // The user's way to end it: nothing went wrong.
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [lastRun] _ in
            MainActor.assumeIsolated { lastRun.onScreen(false) }
        }
        systemReports.heard = { [log] text in log.add(LogLine(by: .app, level: .error, text)) }
        MXMetricManager.shared.add(systemReports)
    }
}

/// The system's own word on how the app ended: also of what nothing in the app can see (a main thread that hung).
final class SystemReports: NSObject, MXMetricManagerSubscriber {
    @MainActor var heard: (String) -> Void = { _ in }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let texts = payloads.flatMap { $0.crashDiagnostics ?? [] }.map { crash in
            let kind = [crash.terminationReason, crash.exceptionType.map { "exception \($0)" }, crash.signal.map { CrashReport.name(of: $0.int32Value) }]
            return (["system report: version \(crash.applicationVersion) (\(crash.metaData.applicationBuildVersion))", kind.compactMap { $0 }.joined(separator: ", ")]
                + SystemStack.lines(crash.callStackTree.jsonRepresentation())).joined(separator: "\n")
        }
        guard !texts.isEmpty else { return }
        Task { @MainActor in texts.forEach(heard) }
    }
}
