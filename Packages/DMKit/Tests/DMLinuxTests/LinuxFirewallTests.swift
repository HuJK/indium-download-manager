import DMCore
@testable import DMLinux
import Foundation
import XCTest

#if canImport(CIndiumLinux)
/// Who may come in (防火牆設定 → L3, Inbound): a program in a container listens on every address, and
/// this Mac asks it from its network address, which is not loopback.
@MainActor
final class LinuxFirewallTests: XCTestCase {
    private static let program = """
    package main

    import ("fmt"; "net"; "os")

    func main() {
    \ttcp, err := net.Listen("tcp4", "0.0.0.0:"+os.Args[1])
    \tif err != nil { fmt.Println("tcp", err); os.Exit(1) }
    \tudp, err := net.ListenPacket("udp4", "0.0.0.0:"+os.Args[1])
    \tif err != nil { fmt.Println("udp", err); os.Exit(1) }
    \tfmt.Println("ready")
    \tgo func() {
    \t\tbuffer := make([]byte, 100)
    \t\tfor {
    \t\t\tn, from, err := udp.ReadFrom(buffer)
    \t\t\tif err != nil { return }
    \t\t\tudp.WriteTo(buffer[:n], from)
    \t\t}
    \t}()
    \tfor {
    \t\tconn, err := tcp.Accept()
    \t\tif err != nil { fmt.Println("accept", err); return }
    \t\tconn.Write([]byte("hi"))
    \t\tconn.Close()
    \t}
    }
    """

    private func run(_ tool: String, _ arguments: [String], in folder: URL, _ more: [String: String] = [:]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool] + arguments
        process.currentDirectoryURL = folder
        var env = ProcessInfo.processInfo.environment.merging(more) { $1 }
        env["PATH"] = (env["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin"
        process.environment = env
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// This Mac's own address on its network.
    private func networkAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var next = list
        while let item = next?.pointee {
            defer { next = item.ifa_next }
            guard let address = item.ifa_addr, address.pointee.sa_family == UInt8(AF_INET), String(cString: item.ifa_name).hasPrefix("en") else { continue }
            let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
            return IPAddress(bytes: bytes)?.description
        }
        return nil
    }

    /// What the program answers, nil for nothing within a second and a half.
    private nonisolated func ask(_ host: String, _ port: UInt16, udp: Bool) -> String? {
        let fd = socket(AF_INET, udp ? SOCK_DGRAM : SOCK_STREAM, 0)
        defer { close(fd) }
        var wait = timeval(tv_sec: 1, tv_usec: 500_000), address = sockaddr_in()
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &address.sin_addr)
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, 16) } }
        guard connected == 0 else { return nil }
        if udp { send(fd, "hi", 2, 0) }
        var buffer = [UInt8](repeating: 0, count: 16)
        let count = recv(fd, &buffer, 16, 0)
        return count > 0 ? String(decoding: buffer[..<count], as: UTF8.self) : nil
    }

    func testOnlyNamedPeersReachAListener() async throws {
        guard let mine = networkAddress() else { throw XCTSkip("no network address") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linux-fw-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("image")
        for dir in ["etc", "tmp", "bin"] { try FileManager.default.createDirectory(at: image.appendingPathComponent(dir), withIntermediateDirectories: true) }
        try Data(Self.program.utf8).write(to: root.appendingPathComponent("main.go"))
        let built = try run("go", ["build", "-o", "image/bin/listen", "main.go"], in: root,
                            ["GOOS": "linux", "GOARCH": "arm64", "CGO_ENABLED": "0", "GO111MODULE": "off", "GOFLAGS": ""])
        guard built == 0 else { throw XCTSkip("Go missing?") }
        XCTAssertEqual(try run("tar", ["-czf", "image.tar.gz", "-C", "image", "."], in: root, ["COPYFILE_DISABLE": "1"]), 0)
        let archive = root.appendingPathComponent("image.tar.gz"), (size, sha) = try LinuxImageStore.digest(archive)
        let environment = LinuxEnvironment(folder: LinuxDaemonEngineTests.environmentFolder,
                                           catalog: LinuxImageCatalog([LinuxImage(name: "alpine:3.22.8", url: archive, sha256: sha, size: size)]))
        let guest = try await environment.prepareRoot(key: "fw", image: "alpine:3.22.8", overlay: nil, stamp: root.appendingPathComponent("stamp"))

        let port = UInt16.random(in: 20000..<40000), backend = environment.backend
        let container = try XCTUnwrap(backend.allocate())
        let output = Pipe(), fd = output.fileHandleForWriting.fileDescriptor
        _ = try await backend.run {
            try backend.start(container, network: [.tcp, .udp, .listen, .anyHost], root: guest, argv: ["/bin/listen", "\(port)"], env: ["PATH=/bin"], output: fd)
        }
        defer {
            backend.signal(container, 9)
            backend.release(container)
            Firewall.shared.apply(FirewallRules())
        }
        let said = await Task.detached { String(decoding: output.fileHandleForReading.availableData, as: UTF8.self) }.value
        XCTAssertEqual(said, "ready\n")

        func reached(_ host: String) async -> [Bool] {
            await Task.detached { [self] in [ask(host, port, udp: false) == "hi", ask(host, port, udp: true) == "hi"] }.value
        }
        func rule(_ endpoint: String, _ action: FirewallRules.Action) -> FirewallRules.Packet {
            .init(direction: .inbound, endpoints: [FirewallEndpoint(endpoint)!], action: action)
        }
        var result = await reached(mine)
        XCTAssertEqual(result, [true, true], "no rules")
        Firewall.shared.apply(FirewallRules(packets: [rule("*:\(port)", .drop)]))
        result = await reached(mine)
        XCTAssertEqual(result, [false, false], "nobody may come in")
        result = await reached("127.0.0.1")
        XCTAssertEqual(result, [true, true], "the app itself may")
        Firewall.shared.apply(FirewallRules(packets: [rule(mine, .allow), rule("*", .drop)]))
        result = await reached(mine)
        XCTAssertEqual(result, [true, true], "one address may")
        Firewall.shared.apply(FirewallRules(packets: [rule("*:1", .drop)]))
        result = await reached(mine)
        XCTAssertEqual(result, [true, true], "a rule for another port")
    }
}
#endif
