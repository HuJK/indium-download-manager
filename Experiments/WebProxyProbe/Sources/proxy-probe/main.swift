// usage: proxy-probe [report.json] [seconds per case] [words in the names of the cases to run]
//        proxy-probe divert [report.json]
//
// Opens a small window on macOS, plays each test stream in a web view directly and through the
// loopback proxy, and prints what the proxy saw.

#if os(macOS)
import AppKit
import Foundation
import ProbeCore

let application = NSApplication.shared
application.setActivationPolicy(.accessory)

Task { @MainActor in
    let arguments = Array(CommandLine.arguments.dropFirst())
    let seconds = arguments.dropFirst().first.flatMap(Double.init) ?? 15
    let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 320, height: 240), styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.title = "proxy probe"
    window.orderFrontRegardless()
    if arguments.first == "divert" {
        // The second experiment: a request under way turned into a download.
        do {
            let probe = DivertProbe()
            probe.attach = { window.contentView = $0 }
            probe.detach = { _ in window.contentView = nil }
            probe.progress = { FileHandle.standardError.write(Data("... \($0)\n".utf8)) }
            let report = try await probe.run()
            print(describe(report))
            if let path = arguments.dropFirst().first {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try encoder.encode(report).write(to: URL(fileURLWithPath: path))
            }
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("failed: \(error)\n".utf8))
            exit(1)
        }
    }
    do {
        let probe = try await Probe.make()
        probe.attach = { window.contentView = $0 }
        probe.detach = { _ in window.contentView = nil }
        probe.progress = { FileHandle.standardError.write(Data("... \($0)\n".utf8)) }
        let results = await probe.runAll(ProbeItem.matching(arguments.dropFirst(2).first), seconds: seconds)
        print(describe(results))
        if let path = arguments.first {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(results).write(to: URL(fileURLWithPath: path))
        }
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("failed: \(error)\n".utf8))
        exit(1)
    }
}
application.run()
#else
print("proxy-probe runs on macOS; on iOS use the SimApp target.")
#endif
