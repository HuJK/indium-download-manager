import DMCore
import Foundation
import XCTest

#if os(Windows)
// It has none; the recorder writes the numbers that Linux has.
private let SIGBUS: Int32 = 7, SIGTRAP: Int32 = 5
#endif

/// What is known at the next launch of how the app ended.
final class CrashTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    #if os(Windows)
    private let program = "crash-probe.exe"
    #else
    private let program = "crash-probe"
    #endif

    /// Runs the probe. The signal it ended with (0: by itself), and what it left.
    private func end(_ how: String) throws -> (signal: Int32, report: CrashReport?) {
        let products = Bundle(for: Self.self).bundleURL.pathExtension == "xctest" ? Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            : URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        let process = Process(), file = folder.appendingPathComponent(how)
        process.executableURL = products.appendingPathComponent(program)
        process.arguments = [file.path, how]
        process.standardError = FileHandle.nullDevice
        // Swift's own way to tell of a crash, on Linux, goes on after a signal that was sent.
        process.environment = ProcessInfo.processInfo.environment.merging(["SWIFT_BACKTRACE": "enable=no"]) { $1 }
        try process.run()
        process.waitUntilExit()
        let report = CrashReport(try String(contentsOf: file, encoding: .utf8))
        #if os(Windows)
        // It ends with a number of the system's.
        return (process.terminationReason == .uncaughtSignal || process.terminationStatus == 3 ? report?.signal ?? -1 : 0, report)
        #else
        return (process.terminationReason == .uncaughtSignal ? process.terminationStatus : 0, report)
        #endif
    }

    private let task = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    func testAMemoryErrorNamesItsPlugin() throws {
        let (signal, report) = try end("memory")
        XCTAssertTrue([SIGSEGV, SIGBUS].contains(signal), "\(signal)")
        let r = try XCTUnwrap(report)
        XCTAssertEqual(r.signal, signal)
        XCTAssertEqual(r.address, "0x5000")
        XCTAssertEqual(r.label, RunLabel("wasm", plugin: "market/broken", task: task))
        XCTAssertEqual(r.running, [try XCTUnwrap(r.label)])
        XCTAssertEqual(r.cause, .plugin("market/broken"))
        XCTAssertEqual(r.about, "probe 1")
        XCTAssertLessThan(abs(r.date.timeIntervalSinceNow), 30)
        #if canImport(Darwin)
        XCTAssertTrue(r.frames.contains { $0.image == "crash-probe" && $0.build.count == 32 }, r.text)
        #elseif os(Windows)
        XCTAssertTrue(r.frames.contains { $0.image == "crash-probe.exe" && $0.build.count > 8 }, r.text)
        #else
        // Linux has no name for the program itself, Android has its file's.
        XCTAssertTrue(r.frames.contains { ["program", "crash-probe"].contains($0.image) }, r.text)
        #endif
        XCTAssertTrue(r.text.contains("in wasm market/broken 11111111"), r.text)
    }

    func testALibraryThatGivesUp() throws {
        let (signal, report) = try end("abort")
        XCTAssertEqual(signal, SIGABRT)
        XCTAssertEqual(report?.cause, .plugin("market/broken"))
        let trap = try end("trap")
        XCTAssertTrue([SIGTRAP, SIGILL].contains(trap.signal), "\(trap.signal)")
        XCTAssertEqual(trap.report?.cause, .plugin("market/broken"))
    }

    /// No room is left on the stack to say so: it is said on another.
    func testAStackThatRanOver() throws {
        let (signal, report) = try end("stack")
        XCTAssertTrue([SIGSEGV, SIGBUS].contains(signal), "\(signal)")
        XCTAssertEqual(report?.cause, .plugin("market/broken"))
        let main = try end("main")
        XCTAssertNotEqual(main.signal, 0)
        XCTAssertEqual(main.report?.cause, .unknown)
    }

    func testWorkThatIsOverIsNotBlamed() throws {
        let r = try XCTUnwrap(end("after").report)
        XCTAssertEqual(r.cause, .unknown)
        XCTAssertEqual(r.running, [RunLabel("js", plugin: "market/fine")])
    }

    func testAThreadOfAContainer() throws {
        let r = try XCTUnwrap(end("group").report)
        XCTAssertEqual(r.cause, .plugin("market/linux"))
        XCTAssertEqual(r.running.count, 2)
    }

    /// Several at once: one tells, and it ends all the same.
    func testSeveralAtOnce() throws {
        for _ in 0 ..< 5 {
            let (signal, report) = try end("two")
            XCTAssertNotEqual(signal, 0)
            guard case .plugin = report?.cause else { return XCTFail(report?.text ?? "nothing written") }
        }
    }

    #if os(Windows)
    /// Windows would lose them without a word. (What must not be taken for one: Windows/test/crash.c.)
    func testCodeThatWasMadeAtRunTime() throws {
        for how in ["made", "made-calls"] {
            let (signal, report) = try end(how)
            XCTAssertEqual(signal, SIGSEGV, how)
            XCTAssertEqual(report?.address, "0x5000", how)
            XCTAssertEqual(report?.cause, .plugin("market/broken"), how)
        }
    }
    #endif

    #if !os(Windows)
    func testWhatIsSentFromOutsideStillEndsIt() throws {
        let (signal, report) = try end("sent")
        XCTAssertEqual(signal, SIGSEGV)
        XCTAssertNotNil(report)
        let aborted = try end("sent-abort")
        XCTAssertEqual(aborted.signal, SIGABRT)
        XCTAssertNotNil(aborted.report)
        XCTAssertNil(try end("fine").report)
    }
    #endif

    /// MetricKit's JSON.
    func testTheSystemsReport() {
        let json = """
        {"callStackPerThread": true, "callStacks": [
          {"threadAttributed": false, "callStackRootFrames": [{"binaryName": "other", "offsetIntoBinaryTextSegment": 1}]},
          {"threadAttributed": true, "callStackRootFrames": [{"binaryUUID": "70B89F27-1634-3580-A695-57CDB41D7743", "offsetIntoBinaryTextSegment": 165304,
            "sampleCount": 1, "binaryName": "Indium", "address": 7170766264, "subFrames": [{"binaryName": "libdyld.dylib", "offsetIntoBinaryTextSegment": 16}]}]}]}
        """
        XCTAssertEqual(SystemStack.lines(Data(json.utf8)), ["0 Indium +0x285b8", "1 libdyld.dylib +0x10", "Indium 70b89f2716343580a69557cdb41d7743"])
        XCTAssertEqual(SystemStack.lines(Data("{}".utf8)), [])
    }

    func testLibrariesOfTheirOwn() throws {
        func report(_ lines: String...) throws -> CrashReport {
            var report = try XCTUnwrap(CrashReport((["signal 11"] + lines).joined(separator: "\n")))
            report.engines = EngineDeclaration.withMadeUp
            return report
        }
        XCTAssertEqual(try report("frame 0x10 - libsystem_malloc.dylib", "frame 0x20 - Flock").cause, .engine("builtin/flock", task: nil))
        for name in ["IndiumCurl", "indiumcurl.dll", "libindiumcurl.so"] { XCTAssertEqual(try report("frame 0x20 - \(name)").cause, .engine("builtin/libcurl", task: nil)) }
        let ffmpeg = "running ffmpeg\tmarket/a\t"
        XCTAssertEqual(try report("frame 0x20 - IndiumMedia", ffmpeg, "running js\tmarket/b\t").cause, .plugin("market/a"))
        XCTAssertEqual(try report("frame 0x20 - IndiumMedia", ffmpeg, "running ffmpeg\tmarket/b\t").cause, .unknown)
        XCTAssertEqual(try report("frame 0x20 - Indium", ffmpeg).cause, .unknown)
        XCTAssertEqual(try report("label builtin/swarm\t\t").cause, .engine("builtin/swarm", task: nil))
        XCTAssertEqual(try report("frame 0x20 - libindium_media.so", "running linux.video\tmarket/a\t").cause, .plugin("market/a"))
        // A graphics card's driver: called by the video devices, on a thread of its own, or gone astray.
        for driver in [["frame 0x10 - mfx_mft_h264ve_64.dll", "frame 0x20 - indium_media.dll"], ["frame 0x10 - igd11dxva64.dll", "frame 0x20 - KERNEL32.DLL"], ["frame 0x10 - iHD_drv_video.so"], []] {
            XCTAssertTrue(try report(driver.joined(separator: "\n")).mayBeDriver, "\(driver)")
        }
        for other in ["frame 0x10 - ntdll.dll\nframe 0x20 - Indium.exe", "frame 0x10 - jvm.dll", "frame 0x10 - indiumffmpeg.dll", "frame 0x10 - indiumcurl.dll", "label linux.video\tmarket/a\t"] {
            XCTAssertFalse(try report(other).mayBeDriver, other)
        }
        XCTAssertNil(CrashReport(""))
        XCTAssertNil(CrashReport("about Indium 1\n"))
    }
}
