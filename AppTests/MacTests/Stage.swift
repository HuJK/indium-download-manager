import AppKit
import ScreenCaptureKit
import Vision
import XCTest
@testable import Indium

/// The app under test, which drives and looks at its own windows: no other program, and no permission of the system's, is
/// needed. What it sees is saved as pictures where `INDIUM_SHOTS` says.
@MainActor
enum Stage {
    static var shell: DesktopShell { AppDelegate.shell }
    static var windows: [NSWindow] { NSApp.windows.filter { $0.isVisible && $0.alphaValue > 0 && $0.styleMask.contains(.titled) } }
    static var main: NSWindow? { windows.first { $0.identifier?.rawValue.hasPrefix(IndiumApp.mainWindow) == true } }

    /// The data of the tests is not the user's.
    static func requireOwnHome() throws {
        let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] ?? ""
        try XCTSkipIf(home.isEmpty || !AppModel.shared.layout.supportRoot.path.hasPrefix(home), "set CFFIXED_USER_HOME: these tests change the app's data")
    }

    static func until(_ what: String, _ seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { XCTFail("not in time: \(what)", file: file, line: line); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    static func rest(_ seconds: Double = 0.6) async throws { try await Task.sleep(for: .seconds(seconds)) }

    /// A picture of one window.
    private static func picture(of window: NSWindow, times scale: Int = 1) async throws -> CGImage {
        let content = try await SCShareableContent.currentProcess
        let found = try XCTUnwrap(content.windows.first { $0.windowID == CGWindowID(window.windowNumber) }, "no picture of \(window.title)")
        let configuration = SCStreamConfiguration()
        configuration.width = Int(found.frame.width) * scale
        configuration.height = Int(found.frame.height) * scale
        configuration.showsCursor = false
        configuration.scalesToFit = true
        if #available(macOS 14.2, *) { configuration.includeChildWindows = false }
        return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: found), configuration: configuration)
    }

    static func shoot(_ window: NSWindow?, _ name: String) async throws {
        guard let folder = ProcessInfo.processInfo.environment["INDIUM_SHOTS"], let window else { return }
        let data = NSBitmapImageRep(cgImage: try await picture(of: window)).representation(using: .png, properties: [:])
        try data?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    /// The app comes to the front, as when the user opens it again: it may not take that place by itself.
    static func toFront(_ window: NSWindow, file: StaticString = #filePath, line: UInt = #line) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
        for _ in 0..<50 where !(NSApp.isActive && window.isKeyWindow) {
            window.makeKeyAndOrderFront(nil)
            try await rest(0.1)
        }
        try XCTSkipUnless(NSApp.isActive && window.isKeyWindow, "another program stays in front", file: file, line: line)
    }

    // MARK: What a user does

    /// What can be read in a window, and where (in the window's own coordinates).
    static func texts(in window: NSWindow) async throws -> [(text: String, place: CGRect)] {
        let request = VNRecognizeTextRequest(), image = try await picture(of: window, times: 2), size = window.frame.size
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { found in
            guard let text = found.topCandidates(1).first?.string else { return nil }
            let box = found.boundingBox
            return (text, CGRect(x: box.minX * size.width, y: box.minY * size.height, width: box.width * size.width, height: box.height * size.height))
        }
    }

    /// Clicks on a word that can be read in the window: the last one, since titles come before buttons.
    static func click(_ name: String, in window: NSWindow?, times: Int = 1, right: Bool = false, file: StaticString = #filePath, line: UInt = #line) async throws {
        let window = try XCTUnwrap(window, file: file, line: line)
        var seen: [(text: String, place: CGRect)] = []
        for _ in 0..<12 {
            seen = try await texts(in: window)
            if let found = seen.last(where: { $0.text == name }) ?? seen.last(where: { $0.text.hasSuffix(" " + name) || $0.text.hasPrefix(name + " ") }) {
                return click(CGPoint(x: found.place.midX, y: found.place.midY), in: window, times: times, right: right)
            }
            try await rest(0.2)
        }
        XCTFail("cannot see \"\(name)\" among \(seen.map(\.text))", file: file, line: line)
    }

    static func click(_ point: CGPoint, in window: NSWindow, times: Int = 1, right: Bool = false) {
        window.makeKeyAndOrderFront(nil)
        for count in 1...times {
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
            }
            // The button's own loop waits for the end of the press.
            NSApp.postEvent(event(right ? .rightMouseUp : .leftMouseUp), atStart: false)
            window.sendEvent(event(right ? .rightMouseDown : .leftMouseDown))
        }
    }

    /// The buttons of the system's own questions (`NSAlert`).
    static func answer(_ name: String, in window: NSWindow?, file: StaticString = #filePath, line: UInt = #line) throws {
        var open = [window?.contentView].compactMap { $0 }
        while let view = open.popLast() {
            if let button = view as? NSButton, button.title == name { return button.performClick(nil) }
            open += view.subviews
        }
        XCTFail("no button \"\(name)\"", file: file, line: line)
    }

    /// The list of the main window gets the keys.
    static func focusList() -> Bool {
        var open = [main?.contentView].compactMap { $0 }
        while let view = open.popLast() {
            if let table = view as? NSTableView, table.numberOfColumns > 1 { return main?.makeFirstResponder(table) == true }
            open += view.subviews
        }
        return false
    }

    static func key(_ characters: String, code: UInt16, in window: NSWindow?) {
        guard let window else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                             context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code).map(window.sendEvent)
        }
    }

    /// Chooses an item of the menu bar.
    static func choose(_ path: String..., file: StaticString = #filePath, line: UInt = #line) async throws {
        var item: NSMenuItem?, menu: NSMenu?
        for _ in 0..<20 {
            menu = NSApp.mainMenu
            for name in path.dropLast() { menu = menu?.items.first { $0.title == name }?.submenu }
            menu.map { $0.delegate?.menuNeedsUpdate?($0) }
            menu?.update()
            item = menu?.items.first { $0.title == path.last }
            if item?.isEnabled == true { break }
            try await rest(0.1)
        }
        let found = try XCTUnwrap(item, "no menu item \(path) among \(menu?.items.map(\.title) ?? [])", file: file, line: line)
        XCTAssertTrue(found.isEnabled, "\(path) cannot be chosen: \(menu?.items.map { "\($0.title) \($0.isEnabled)" } ?? [])", file: file, line: line)
        menu?.performActionForItem(at: menu!.index(of: found))
    }
}
