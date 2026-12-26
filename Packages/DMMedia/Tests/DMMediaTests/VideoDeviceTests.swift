import DMCore
@testable import DMLinux
import DMMedia
import Foundation
import XCTest

/// /dev/video0 and /dev/video1 of the Linux environment, used by a program written after V4L2's documentation (`video`, needs
/// Go). What it decodes has to be, picture by picture, what FFmpeg decodes by itself.
final class VideoDeviceTests: XCTestCase {
    private var root: URL!
    private var host: URL { root.appendingPathComponent("host") }
    private let core = FFmpeg(), fm = FileManager.default
    private var environment: LinuxEnvironment!

    override func setUp() async throws {
        guard LinuxBackend.isAvailable else { throw XCTSkip("no Linux backend on this platform") }
        root = fm.temporaryDirectory.appendingPathComponent("video-\(UUID().uuidString)")
        let base = root.appendingPathComponent("base"), archive = root.appendingPathComponent("base.tar.gz")
        for folder in [host, base.appendingPathComponent("bin")] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("video")
        guard try run(["go", "build", "-o", base.appendingPathComponent("bin/video").path, "."], in: source) else { throw XCTSkip("the test program did not build (Go missing?)") }
        XCTAssertTrue(try run(["tar", "--no-xattrs", "-czf", archive.path, "-C", base.path, "."], in: root))
        let (size, sha) = try LinuxImageStore.digest(archive)
        environment = LinuxEnvironment(folder: root.appendingPathComponent("Linux"), catalog: LinuxImageCatalog([LinuxImage(name: "alpine:3.22.8", url: archive, sha256: sha, size: size)]))
        environment.backend.setVideo(FFmpeg.videoDevices)
    }
    override func tearDown() { if let root { try? fm.removeItem(at: root) } }

    private func run(_ words: [String], in folder: URL) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = words
        process.currentDirectoryURL = folder
        process.environment = ProcessInfo.processInfo.environment.merging(["GOOS": "linux", "GOARCH": "arm64", "CGO_ENABLED": "0", "COPYFILE_DISABLE": "1"]) { $1 }
        process.environment?["PATH", default: "/usr/bin:/bin"] += ":/opt/homebrew/bin:/usr/local/go/bin"
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// What the program says in a container of its own.
    private func video(_ words: String..., flags: LinuxBackend.NetworkFlags = .video) async throws -> [String] {
        let key = UUID().uuidString, backend = environment.backend, host = host
        let guest = try await environment.open(key: key, image: "alpine:3.22.8"), number = try XCTUnwrap(backend.allocate())
        let output = Pipe(), fd = output.fileHandleForWriting.fileDescriptor
        _ = try await backend.run {
            try backend.mount(host, in: guest, at: "/host")
            return try backend.start(number, network: flags, root: guest, argv: ["/bin/video"] + words, env: ["GOMAXPROCS=2"], output: fd)
        }
        try output.fileHandleForWriting.close()
        let said = await Task.detached { String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }.value
        backend.release(number)
        let closed = await environment.close(root: guest)
        XCTAssertTrue(closed)
        return said.split(separator: "\n").map(String.init)
    }

    private func film(_ name: String, _ size: String, _ codec: String, seconds: Int = 1) async throws {
        try await core.run(MediaJob(["-f", "lavfi", "-i", "testsrc2=size=\(size):rate=25:duration=\(seconds)", "-c:v", "\(codec)_videotoolbox", "-b:v", "1M", "-bf", "2", "-g", "12",
                                     "-bsf:v", "\(codec)_metadata=aud=insert", name], in: host))
    }

    /// The sums of a film's pictures.
    private func pictures(_ name: String, _ layout: String = "yuv420p") async throws -> [String] {
        try await core.run(MediaJob(["-i", name, "-pix_fmt", layout, "-f", "framemd5", "sums"], in: host))
        return try String(contentsOf: host.appendingPathComponent("sums"), encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }
            .compactMap { $0.split(separator: " ").last.map(String.init) }
    }

    private func join(_ names: [String], as name: String) throws {
        try names.reduce(into: Data()) { $0 += try Data(contentsOf: host.appendingPathComponent($1)) }.write(to: host.appendingPathComponent(name))
    }

    private func check(_ said: [String], _ wanted: [String], _ what: String, line: UInt = #line) {
        XCTAssertEqual(said.last, "fine", "\(what): \(said.filter { $0.hasPrefix("WRONG") || $0.hasPrefix("panic") })", line: line)
        let got = said.filter { $0.first?.isNumber == true }.compactMap { $0.split(separator: " ").last.map(String.init) }
        XCTAssertEqual(got.count, wanted.count, what, line: line)
        XCTAssertEqual(zip(got, wanted).filter { $0 != $1 }.count, 0, "\(what): pictures that are others", line: line)
    }

    func testTheCallsAnswerAsLinuxSays() async throws {
        let said = try await video("rules")
        XCTAssertEqual(said, ["fine"])
        let without = try await video("rules", flags: [])
        XCTAssertEqual(without.first, "WRONG: devices []", "only for those who say they want them")
    }

    func testDecodesWhatThereIs() async throws {
        try await film("a.h264", "640x360", "h264", seconds: 2)
        try await film("b.h264", "320x180", "h264")
        try await film("a.hevc", "640x360", "hevc")
        try join(["a.h264", "b.h264", "a.h264"], as: "mix.h264")
        let a = try await pictures("a.h264"), b = try await pictures("b.h264"), c = try await pictures("a.hevc")
        check(try await video("decode", "H264", "/host/a.h264"), a, "H.264")
        check(try await video("decode", "H264", "/host/a.h264", "YU12"), a, "H.264, planar")
        check(try await video("decode", "HEVC", "/host/a.hevc"), c, "HEVC")
        let mixed = try await video("decode", "H264", "/host/mix.h264")
        check(mixed, a + b + a, "another size midway")
        XCTAssertEqual(mixed.filter { $0.contains(" 320x180 ") }.count, b.count)
        check(try await video("decode", "H264", "/host/a.h264", "NV12", "small"), a, "buffers that are too small")
        let again = try await video("decode", "H264", "/host/a.h264", "NV12", "seek")
        // A few from before may still come.
        check(Array(try XCTUnwrap(again.split(separator: "seek").last).suffix(a.count + 1)), a, "after going back")
    }

    /// The system takes the hardware from an app in the background: the pictures go on.
    func testGoesOnWithoutTheHardware() async throws {
        try await film("a.h264", "640x360", "h264", seconds: 2)
        try await film("b.h264", "320x180", "h264")
        try join(["a.h264", "b.h264"], as: "mix.h264")
        let wanted = try await pictures("a.h264") + pictures("b.h264")
        defer { unsetenv("INDIUM_VIDEO_LOSES_HARDWARE") }
        // The last: when nothing more comes, and it is to give the rest.
        for packet in ["0", "17", "24", "55", "\(UInt64.max)"] {
            setenv("INDIUM_VIDEO_LOSES_HARDWARE", packet, 1)
            check(try await video("decode", "H264", "/host/mix.h264"), wanted, "lost at \(packet)")
        }
    }

    /// The same while it encodes: every picture is in what came out, and the stream begins anew where another went on.
    func testEncodesOnWithoutTheHardware() async throws {
        defer { unsetenv("INDIUM_VIDEO_LOSES_HARDWARE") }
        for packet in ["0", "10", "35"] {
            setenv("INDIUM_VIDEO_LOSES_HARDWARE", packet, 1)
            for (codec, name) in [("H264", "l.h264"), ("HEVC", "l.hevc")] {
                let said = try await video("encode", codec, "320", "180", "40", "/host/\(name)")
                XCTAssertEqual(said.last, "fine", "\(codec), lost at \(packet)")
                XCTAssertEqual(said.dropLast().map { $0.split(separator: " ")[0] }, (0..<40).map { "\($0)" }, "\(codec), lost at \(packet)")
                let made = try await pictures(name)
                XCTAssertEqual(made.count, 40, "\(codec), lost at \(packet)")
            }
        }
    }

    /// Some streams cut off what is on the left and above, too.
    func testCutsOffOnEverySide() async throws {
        for codec in ["h264", "hevc"] {
            try await core.run(MediaJob(["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=1", "-c:v", "\(codec)_videotoolbox", "-b:v", "1M", "-g", "12",
                                         "-bsf:v", "\(codec)_metadata=aud=insert:crop_left=32:crop_top=16:crop_right=6:crop_bottom=10", "c.\(codec)"], in: host))
            try await core.run(MediaJob(["-flags", "unaligned", "-i", "c.\(codec)", "-pix_fmt", "yuv420p", "-f", "framemd5", "sums"], in: host))
            let wanted = try String(contentsOf: host.appendingPathComponent("sums"), encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }.compactMap { $0.split(separator: " ").last.map(String.init) }
            let said = try await video("decode", codec == "h264" ? "H264" : "HEVC", "/host/c.\(codec)")
            check(said, wanted, codec)
            XCTAssertEqual(said.filter { $0.contains(" 602x342 ") }.count, wanted.count, codec)
        }
    }

    func testEncodes() async throws {
        for (codec, name) in [("H264", "e.h264"), ("HEVC", "e.hevc"), ("VP80", "e.vp8"), ("VP90", "e.vp9")] {
            let said = try await video("encode", codec, "320", "180", "40", "/host/\(name)")
            XCTAssertEqual(said.last, "fine", codec)
            XCTAssertEqual(said.dropLast().map { $0.split(separator: " ")[0] }, (0..<40).map { "\($0)" }, codec)
            let keys = said.filter { $0.hasSuffix(" key") }
            XCTAssertEqual(keys.first, "0 key", codec)
            XCTAssertTrue(keys.contains("30 key"), "\(codec): the one asked for, \(keys)")
            guard codec.hasPrefix("V") else {
                let made = try await pictures(name)
                XCTAssertEqual(made.count, 40, codec)
                continue
            }
            let back = try await video("decode", codec, "/host/\(name)")
            XCTAssertEqual(back.last, "fine", codec)
            XCTAssertEqual(back.count, 41, codec)
        }
    }
}
