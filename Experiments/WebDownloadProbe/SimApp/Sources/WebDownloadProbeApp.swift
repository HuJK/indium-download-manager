import SwiftUI
import UIKit
import WebKit

// Runs the probe once at launch and writes report.json to Documents.
@main
struct WebDownloadProbeApp: App {
    var body: some Scene {
        WindowGroup { ProbeView() }
    }
}

struct ProbeView: View {
    @StateObject private var model = ProbeModel()

    var body: some View {
        VStack(spacing: 16) {
            Text(model.status).font(.footnote)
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
    @Published var status = "running"
    let container = UIView()
    private var started = false

    func run() async {
        guard !started else { return }
        started = true
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // run-simulator.sh waits for this file to go.
        defer { try? FileManager.default.removeItem(at: documents.appendingPathComponent("pending")) }
        let report: String
        do {
            var result = try await Probe().run { [container] in container.addSubview($0) }
            result["system"] = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
            report = render(result)
            status = "done"
        } catch {
            report = "failed: \(error)"
            status = report
        }
        try? report.write(to: documents.appendingPathComponent("report.json"), atomically: true, encoding: .utf8)
    }
}
