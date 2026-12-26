import DMCore
import Foundation
import MetricKit

/// The system's own word on how the app ended: also of what nothing in the app can see (a main thread that hung).
final class SystemReports: NSObject, MXMetricManagerSubscriber {
    @MainActor private var heard: (String) -> Void = { _ in }

    /// Also what the system says on the way: that memory is short, and that the user ends the app.
    @MainActor
    func begin(_ model: AppModel) {
        if let short = System.memoryIsShort {
            NotificationCenter.default.addObserver(forName: short, object: nil, queue: .main) { [lastRun = model.lastRun] _ in
                MainActor.assumeIsolated { lastRun.memoryIsShort() }
            }
        }
        // The user's way to end it: nothing went wrong.
        NotificationCenter.default.addObserver(forName: System.willTerminate, object: nil, queue: .main) { [lastRun = model.lastRun] _ in
            MainActor.assumeIsolated { lastRun.onScreen(false) }
        }
        heard = { [log = model.log] text in log.add(LogLine(by: .app, level: .error, text)) }
        MXMetricManager.shared.add(self)
    }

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
