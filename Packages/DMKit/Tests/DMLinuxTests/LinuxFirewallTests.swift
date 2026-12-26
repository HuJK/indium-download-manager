import DMCore
@testable import DMLinux
import DMTestSupport
import Foundation
import XCTest
#if canImport(Android)
import Android
#endif

#if canImport(CIndiumLinux)
/// Who may come in (Settings > Firewall, L3, Inbound): a program in a container listens on every address, and
/// this Mac asks it from its network address, which is not loopback.
@MainActor
final class LinuxFirewallTests: XCTestCase {
    private static let sources = sourceFile(#filePath).deletingLastPathComponent()

    /// This computer's own address on its network.
    private func networkAddress() async -> String? {
        #if os(Windows)
        return (try? await Firewall.lookUp(ProcessInfo.processInfo.environment["COMPUTERNAME"] ?? ""))?.first { $0.bytes.count == 4 && $0.bytes[0] != 127 }?.description
        #else
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var next = list
        while let item = next?.pointee {
            defer { next = item.ifa_next }
            guard let address = item.ifa_addr, address.pointee.sa_family == UInt8(AF_INET), ["en", "eth", "wl"].contains(where: String(cString: item.ifa_name!).hasPrefix) else { continue }
            let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
            return IPAddress(bytes: bytes)?.description
        }
        return nil
        #endif
    }

    /// What the program answers, nil for nothing within a second and a half.
    private nonisolated func ask(_ host: String, _ port: UInt16, udp: Bool) -> String? {
        askOnce(udp ? Data("hi".utf8) : Data(), host: host, port: port, tcp: !udp, seconds: 1.5).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The program, listening for TCP and UDP on `port` in a container of its own; what stops it.
    private func listening(_ key: String, on port: UInt16) async throws -> () -> Void {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linux-fw-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("image")
        for dir in ["etc", "tmp", "bin"] { try FileManager.default.createDirectory(at: image.appendingPathComponent(dir), withIntermediateDirectories: true) }
        try Guests.program(Self.sources.appendingPathComponent("listen"), to: image.appendingPathComponent("bin/listen"))
        let archive = root.appendingPathComponent("image.tar.gz")
        try Guests.pack(image, to: archive)
        let (size, sha) = try LinuxImageStore.digest(archive)
        let environment = LinuxEnvironment(folder: LinuxDaemonEngineTests.environmentFolder,
                                           catalog: LinuxImageCatalog([LinuxImage(name: "alpine:3.22.8", url: archive, sha256: sha, size: size)]))
        let guest = try await environment.open(key: key, image: "alpine:3.22.8")

        let backend = environment.backend
        let container = try XCTUnwrap(backend.allocate())
        let output = try OutputPipe()
        _ = try await backend.run {
            try backend.start(container, network: [.tcp, .udp, .listen, .anyHost], root: guest, argv: ["/bin/listen", "\(port)"], env: ["PATH=/bin"], output: output.writer)
        }
        output.closeWriter()
        let stop = {
            backend.signal(container, 9)
            backend.release(container)
            Firewall.shared.apply(FirewallRules())
        }
        let said = await Task.detached { String(decoding: output.read() ?? Data(), as: UTF8.self) }.value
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
        guard let mine = await networkAddress() else { throw XCTSkip("no network address") }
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

    #if canImport(Darwin)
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
    #endif

    /// A container is held to its plugin's rules, by name and by address, and a socket marked with a task to that
    /// task's as well.
    func testAContainerReachesWhatItsPluginMay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linux-scope-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("image")
        for dir in ["etc", "tmp", "bin"] { try FileManager.default.createDirectory(at: image.appendingPathComponent(dir), withIntermediateDirectories: true) }
        try Data("nameserver 192.0.2.53\n".utf8).write(to: image.appendingPathComponent("etc/resolv.conf"))
        try Guests.program(Self.sources.appendingPathComponent("call"), to: image.appendingPathComponent("bin/call"))
        let archive = root.appendingPathComponent("image.tar.gz")
        try Guests.pack(image, to: archive)
        let (size, sha) = try LinuxImageStore.digest(archive)
        let environment = LinuxEnvironment(folder: LinuxDaemonEngineTests.environmentFolder,
                                           catalog: LinuxImageCatalog([LinuxImage(name: "alpine:3.22.8", url: archive, sha256: sha, size: size)]))
        let guest = try await environment.open(key: "scope", image: "alpine:3.22.8")
        let backend = environment.backend

        func call(_ rules: FirewallRules, task: [FirewallRules]? = nil, _ targets: [String]) async throws -> [Bool] {
            let container = try XCTUnwrap(backend.allocate())
            defer { backend.signal(container, 9); backend.release(container) }
            backend.setPolicy(rules, for: container)
            let mark = try XCTUnwrap(backend.mark(task, for: container))
            defer { backend.forget(mark: mark) }
            let output = try OutputPipe()
            defer { output.closeWriter() }
            let words = targets.map { "\($0.hasPrefix("+") ? Int(mark) : 0)," + $0.drop { $0 == "+" } }
            _ = try await backend.run {
                try backend.start(container, network: [.tcp, .udp, .anyHost], root: guest, argv: ["/bin/call"] + words, env: ["PATH=/bin"], output: output.writer)
            }
            output.closeWriter()
            let said = await Task.detached {
                var said = Data()
                while let more = output.read() { said += more }
                return String(decoding: said, as: UTF8.self)
            }.value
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
