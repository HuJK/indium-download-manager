import ProbeCore
import SwiftUI
import UIKit

// Runs the probe once at launch and writes report.txt / report.json to Documents.
@main
struct ProxyProbeApp: App {
    var body: some Scene {
        WindowGroup { ProbeView() }
    }
}

struct ProbeView: View {
    @StateObject private var model = ProbeModel()

    var body: some View {
        VStack(spacing: 16) {
            Text(model.status).font(.footnote).multilineTextAlignment(.center)
            Host(container: model.container).frame(width: 320, height: 240)
        }
        .padding()
        .task { await model.run() }
    }
}

struct Host: UIViewRepresentable {
    let container: UIView
    func makeUIView(context: Context) -> UIView { container }
    func updateUIView(_ view: UIView, context: Context) {}
}

@MainActor
final class ProbeModel: ObservableObject {
    @Published var status = "starting"
    let container = UIView()
    private var started = false

    func run() async {
        guard !started else { return }
        started = true
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // run-simulator.sh waits for this file to go.
        defer { try? FileManager.default.removeItem(at: documents.appendingPathComponent("pending")) }
        if ProcessInfo.processInfo.environment["PROBE_MODE"] == "divert" {
            // The second experiment: a request under way turned into a download.
            do {
                let probe = DivertProbe()
                probe.attach = { [container] view in
                    view.frame = container.bounds
                    container.addSubview(view)
                }
                probe.detach = { $0.removeFromSuperview() }
                probe.progress = { [weak self] in self?.status = $0 }
                let report = try await probe.run()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try encoder.encode(report).write(to: documents.appendingPathComponent("report.json"))
                try describe(report).write(to: documents.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
                status = "done"
            } catch {
                try? "failed: \(error)".write(to: documents.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
                status = "failed: \(error)"
            }
            return
        }
        do {
            let probe = try await Probe.make()
            probe.attach = { [container] view in
                view.frame = container.bounds
                container.addSubview(view)
            }
            probe.detach = { $0.removeFromSuperview() }
            probe.progress = { [weak self] in self?.status = $0 }
            let only = ProcessInfo.processInfo.environment["PROBE_ONLY"]
            let results = await probe.runAll(ProbeItem.matching(only), seconds: 15)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(results).write(to: documents.appendingPathComponent("report.json"))
            try describe(results).write(to: documents.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
            status = "done"
        } catch {
            try? "failed: \(error)".write(to: documents.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
            status = "failed: \(error)"
        }
    }
}
