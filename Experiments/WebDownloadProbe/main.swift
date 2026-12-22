// macOS entry point of WebDownloadProbe; see Probe.swift.
#if os(macOS)
import AppKit

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
Task { @MainActor in
    let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 320, height: 240), styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.title = "web download probe"
    window.orderFrontRegardless()
    do {
        print(render(try await Probe().run { window.contentView = $0 }))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("failed: \(error)\n".utf8))
        exit(1)
    }
}
application.run()
#endif
