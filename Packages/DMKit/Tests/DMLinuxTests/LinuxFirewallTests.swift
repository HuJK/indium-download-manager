import DMCore
@testable import DMLinux
import Foundation
import XCTest

#if canImport(CIndiumLinux)
/// Who may come in (Settings > Firewall, L3, Inbound): a program in a container listens on every address, and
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

    /// The program, listening for TCP and UDP on `port` in a container of its own; what stops it.
    private func listening(_ key: String, on port: UInt16) async throws -> () -> Void {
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
        let guest = try await environment.prepareRoot(key: key, image: "alpine:3.22.8", overlay: nil, stamp: root.appendingPathComponent("stamp"))

        let backend = environment.backend
        let container = try XCTUnwrap(backend.allocate())
        let output = Pipe(), fd = output.fileHandleForWriting.fileDescriptor
        _ = try await backend.run {
            try backend.start(container, network: [.tcp, .udp, .listen, .anyHost], root: guest, argv: ["/bin/listen", "\(port)"], env: ["PATH=/bin"], output: fd)
        }
        let stop = {
            backend.signal(container, 9)
            backend.release(container)
            Firewall.shared.apply(FirewallRules())
        }
        let said = await Task.detached { String(decoding: output.fileHandleForReading.availableData, as: UTF8.self) }.value
        guard said == "ready\n" else {
            stop()
            XCTFail(said)
            throw XCTSkip("the program did not start")
        }
        return stop
    }

    /// Whether the program answers on TCP and on UDP.
    private func reached(_ host: String, _ port: UInt16) async -> [Bool] {
        await Task.detached { [self] in [ask(host, port, udp: false) == "hi", ask(host, port, udp: true) == "hi"] }.value
    }

    func testOnlyNamedPeersReachAListener() async throws {
        guard let mine = networkAddress() else { throw XCTSkip("no network address") }
        let port = UInt16.random(in: 20000..<40000)
        let stop = try await listening("fw", on: port)
        defer { stop() }
        func reached(_ host: String) async -> [Bool] { await self.reached(host, port) }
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

    /// iOS takes sockets back while the app is suspended (TN2277). Here the test does it to the program's listener
    /// and its UDP socket: the numbers stay, the ports go. After the backend put them back the program answers again,
    /// without having noticed (Go waits for them in epoll, which the fork registers again).
    func testSocketsTheSystemTookBackArePutBack() async throws {
        let port = UInt16.random(in: 20000..<40000)
        let stop = try await listening("back", on: port)
        defer { stop() }
        var result = await reached("127.0.0.1", port)
        XCTAssertEqual(result, [true, true])
        let taken = Self.sockets(on: port)
        XCTAssertEqual(taken.map(\.type).sorted(), [SOCK_STREAM, SOCK_DGRAM].sorted())
        for (fd, type) in taken { Self.takeBack(fd, type) }
        result = await reached("127.0.0.1", port)
        XCTAssertEqual(result, [false, false], "nobody there now")

        let backend = LinuxBackend.shared
        let done = backend.socketsMayBeTakenBack()
        XCTAssertEqual(done.replaced, 2)
        XCTAssertEqual(done.failed, 0)
        result = await reached("127.0.0.1", port)
        XCTAssertEqual(result, [true, true])
        XCTAssertEqual(Self.sockets(on: port).map(\.fd).sorted(), taken.map(\.fd).sorted(), "under the same numbers")
    }

    /// This process's sockets bound to `port`: TCP ones with nobody at the other end, and UDP ones.
    private static func sockets(on port: UInt16) -> [(fd: Int32, type: Int32)] {
        (0..<Int32(4096)).compactMap { fd in
            var status = stat()
            guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK else { return nil }
            var type: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &size) == 0 else { return nil }
            var address = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            guard withUnsafeMutablePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }) == 0,
                  address.ss_family == UInt8(AF_INET) || address.ss_family == UInt8(AF_INET6) else { return nil }
            let bound = withUnsafeBytes(of: address) { UInt16(bigEndian: $0.load(fromByteOffset: 2, as: UInt16.self)) }
            guard bound == port else { return nil }
            if type == SOCK_STREAM {
                var peer = sockaddr_storage(), peerLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
                guard withUnsafeMutablePointer(to: &peer, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &peerLength) } }) != 0 else { return nil }
            }
            return (fd, type)
        }
    }

    /// What the system does: everything on it fails, its port is free; the number and its flags stay.
    private static func takeBack(_ fd: Int32, _ type: Int32) {
        var address = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        let flags = fcntl(fd, F_GETFL), descriptor = fcntl(fd, F_GETFD)
        let useless = socket(Int32(address.ss_family), type, 0)
        _ = fcntl(useless, F_SETFL, flags)
        _ = dup2(useless, fd)
        _ = fcntl(fd, F_SETFD, descriptor)
        close(useless)
    }

    private static let caller = """
    package main

    import ("fmt"; "net"; "os"; "syscall"; "time"; "strconv")

    func main() {
    \tfor _, line := range os.Args[1:] {
    \t\tvar mark int
    \t\tvar target string
    \t\tfmt.Sscanf(line, "%d,%s", &mark, &target)
    \t\tdialer := net.Dialer{Timeout: 5 * time.Second, Resolver: &net.Resolver{PreferGo: true}}
    \t\tset := func(_, _ string, c syscall.RawConn) error {
    \t\t\treturn c.Control(func(fd uintptr) { if mark != 0 { syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, 36, mark) } })
    \t\t}
    \t\tdialer.Control = set
    \t\tdialer.Resolver.Dial = func(ctx context.Context, network, address string) (net.Conn, error) {
    \t\t\tinner := net.Dialer{Control: set}
    \t\t\treturn inner.DialContext(ctx, network, address)
    \t\t}
    \t\tconn, err := dialer.Dial("tcp4", target)
    \t\tif err == nil { conn.Close() }
    \t\tfmt.Print(strconv.FormatBool(err == nil), " ")
    \t}
    \tfmt.Println()
    }
    """

    /// A container is held to its plugin's rules, by name and by address, and a socket marked with a task to that
    /// task's as well.
    func testAContainerReachesWhatItsPluginMay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linux-scope-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("image")
        for dir in ["etc", "tmp", "bin"] { try FileManager.default.createDirectory(at: image.appendingPathComponent(dir), withIntermediateDirectories: true) }
        try Data("nameserver 192.0.2.53\n".utf8).write(to: image.appendingPathComponent("etc/resolv.conf"))
        try Data(Self.caller.replacingOccurrences(of: "import (", with: "import (\"context\"; ").utf8).write(to: root.appendingPathComponent("main.go"))
        let built = try run("go", ["build", "-o", "image/bin/call", "main.go"], in: root,
                            ["GOOS": "linux", "GOARCH": "arm64", "CGO_ENABLED": "0", "GO111MODULE": "off", "GOFLAGS": ""])
        guard built == 0 else { throw XCTSkip("Go missing?") }
        XCTAssertEqual(try run("tar", ["-czf", "image.tar.gz", "-C", "image", "."], in: root, ["COPYFILE_DISABLE": "1"]), 0)
        let archive = root.appendingPathComponent("image.tar.gz"), (size, sha) = try LinuxImageStore.digest(archive)
        let environment = LinuxEnvironment(folder: LinuxDaemonEngineTests.environmentFolder,
                                           catalog: LinuxImageCatalog([LinuxImage(name: "alpine:3.22.8", url: archive, sha256: sha, size: size)]))
        let guest = try await environment.prepareRoot(key: "scope", image: "alpine:3.22.8", overlay: nil, stamp: root.appendingPathComponent("stamp"))
        let backend = environment.backend

        func call(_ rules: FirewallRules, task: [FirewallRules]? = nil, _ targets: [String]) async throws -> [Bool] {
            let container = try XCTUnwrap(backend.allocate())
            defer { backend.signal(container, 9); backend.release(container) }
            backend.setPolicy(rules, for: container)
            let mark = try XCTUnwrap(backend.mark(task, for: container))
            defer { backend.forget(mark: mark) }
            let output = Pipe(), fd = output.fileHandleForWriting.fileDescriptor
            let words = targets.map { "\($0.hasPrefix("+") ? Int(mark) : 0)," + $0.drop { $0 == "+" } }
            _ = try await backend.run {
                try backend.start(container, network: [.tcp, .udp, .anyHost], root: guest, argv: ["/bin/call"] + words, env: ["PATH=/bin"], output: fd)
            }
            try output.fileHandleForWriting.close()
            let said = await Task.detached { String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }.value
            return said.split(separator: " ").filter { $0 != "\n" }.map { $0 == "true" }
        }
        guard try await call(FirewallRules(), ["example.com:80", "1.1.1.1:80"]) == [true, true] else { throw XCTSkip("no internet") }
        var result = try await call(FirewallRules(hosts: [HostPattern("example.com")]), ["example.com:80", "1.1.1.1:80", "example.org:80"])
        XCTAssertEqual(result, [true, false, false], "one name")
        result = try await call(FirewallRules(hosts: [HostPattern("1.1.1.1")]), ["1.1.1.1:80", "example.com:80"])
        XCTAssertEqual(result, [true, false], "one address")
        result = try await call(FirewallRules(hosts: [HostPattern("*")]), task: [FirewallRules(hosts: [HostPattern("example.com")])],
                                ["1.1.1.1:80", "+1.1.1.1:80", "+example.com:80"])
        XCTAssertEqual(result, [true, false, true], "a marked socket is the task's")
    }
}
#endif
