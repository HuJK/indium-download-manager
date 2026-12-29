#if canImport(CIndiumLinux)
import CIndiumLinux
import DMCore
import Foundation
#if canImport(Darwin)
import Darwin
#elseif os(Windows)
import WinSDK
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

#if !os(Windows)
// Outside the class: there the names are its own. And glibc has the kinds of sockets as an enumeration, no length in
// an address, and says with each call instead of once that a broken connection is no signal.
private func listenSocket(_ fd: Int32) -> Int32 { listen(fd, 16) }
private func acceptSocket(_ fd: Int32) -> Int32 { accept(fd, nil, nil) }
#if canImport(Glibc)
private let datagrams = Int32(SOCK_DGRAM.rawValue), streams = Int32(SOCK_STREAM.rawValue)
#else
private let datagrams = SOCK_DGRAM, streams = SOCK_STREAM
#endif
#if canImport(Darwin)
private let quietly: Int32 = 0
#else
private let quietly = Int32(MSG_NOSIGNAL)
#endif
#endif

/// The name server the Linux environment's containers get (Settings > Firewall, L4): the emulator sends what
/// they ask on port 53, whichever server they meant, to these loopback sockets. A name the L4 rules
/// drop does not exist (NXDOMAIN); the others are looked up by the system, so VPNs, DNS profiles and
/// network changes work as in the rest of the app.
///
/// A program that connects to an address it knows, or asks over HTTPS, never comes here: only the L3
/// rules see it.
///
/// iOS takes a suspended app's sockets back; `start` notices and opens new ones.
final class LinuxNameServer: @unchecked Sendable {
    static let shared = LinuxNameServer()

    private let queue = DispatchQueue(label: "indium.linux.names", qos: .userInitiated)
    private(set) var ports: (udp4: UInt16, udp6: UInt16, tcp4: UInt16, tcp6: UInt16)?
    #if !os(Windows)
    private var sources: [DispatchSourceRead] = []

    /// Opens the sockets when they are not, or no longer, there.
    func start() {
        queue.sync {
            if !sources.isEmpty, sources.allSatisfy({ Self.port(of: Int32($0.handle)) != nil }) { return }
            open()
        }
    }

    private func open() {
        sources.forEach { $0.cancel() }
        sources = []
        ports = nil
        var found: [UInt16] = []
        for (family, type) in [(AF_INET, datagrams), (AF_INET6, datagrams), (AF_INET, streams), (AF_INET6, streams)] {
            guard let fd = Self.listen(family, type), let port = Self.port(of: fd) else {
                NSLog("[linux] cannot open the name server's sockets: \(String(cString: strerror(errno)))")
                sources.forEach { $0.cancel() }
                sources = []
                return ilx_set_name_server(0, 0, 0, 0)
            }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in
                if type == datagrams { self?.receive(fd) } else { self?.accept(fd) }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
            found.append(port)
        }
        ports = (found[0], found[1], found[2], found[3])
        ilx_set_name_server(found[0], found[1], found[2], found[3])
    }

    private static func listen(_ family: Int32, _ type: Int32) -> Int32? {
        let fd = socket(family, type, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var result: Int32
        if family == AF_INET {
            var address = sockaddr_in()
            #if canImport(Darwin)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
            result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        } else {
            var address = sockaddr_in6()
            #if canImport(Darwin)
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            #endif
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_addr = in6addr_loopback
            result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        }
        if result == 0, type == streams { result = listenSocket(fd) }
        if result != 0 {
            close(fd)
            return nil
        }
        return fd
    }

    private static func port(of fd: Int32) -> UInt16? {
        var address = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard result == 0 else { return nil }
        // The port is at the same place for both families.
        let port = withUnsafeBytes(of: &address) { UInt16($0[2]) << 8 | UInt16($0[3]) }
        return port == 0 ? nil : port
    }

    // MARK: Transports

    private func receive(_ fd: Int32) {
        while true {
            var buffer = [UInt8](repeating: 0, count: 4096)
            var from = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) }
            }
            if count < 0 {
                // The system took the sockets back while the app was suspended.
                if ![EAGAIN, EINTR, ECONNREFUSED].contains(errno) { open() }
                return
            }
            let query = Data(buffer[..<count]), peer = from, size = length
            Self.answer(query, limit: DNSMessage.udpLimit(query), asker: Self.asker(from, tcp: false)) { [weak self] reply in
                guard let self, let reply else { return }
                self.queue.async {
                    var peer = peer
                    guard self.sources.contains(where: { Int32($0.handle) == fd }) else { return }
                    _ = reply.withUnsafeBytes { bytes in
                        withUnsafePointer(to: &peer) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes.baseAddress!, bytes.count, 0, $0, size) }
                        }
                    }
                }
            }
        }
    }

    private func accept(_ listener: Int32) {
        while true {
            let fd = acceptSocket(listener)
            if fd < 0 {
                if ![EAGAIN, EINTR, ECONNABORTED].contains(errno) { open() }
                return
            }
            _ = fcntl(fd, F_SETFL, 0)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            #if canImport(Darwin)
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            #endif
            var wait = timeval(tv_sec: 15, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            Thread.detachNewThread { Self.serve(fd) }
        }
    }

    /// One TCP client: questions with a two-byte length before each, answered in turn.
    private static func serve(_ fd: Int32) {
        defer { close(fd) }
        func read(_ count: Int) -> Data? {
            var data = Data(count: count), got = 0
            while got < count {
                let n = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, count - got, 0) }
                guard n > 0 else { return nil }
                got += n
            }
            return data
        }
        var peer = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) } }
        let asker = asker(peer, tcp: true)
        while let head = read(2), let query = read(Int(head[0]) << 8 | Int(head[1])) {
            let done = DispatchSemaphore(value: 0)
            let box = Box()
            answer(query, limit: 65535, asker: asker) { box.data = $0; done.signal() }
            done.wait()
            guard let reply = box.data else { return }
            let out = Data([UInt8(reply.count >> 8), UInt8(reply.count & 0xff)]) + reply
            guard out.withUnsafeBytes({ send(fd, $0.baseAddress!, $0.count, quietly) }) == out.count else { return }
        }
    }

    #else

    /// Opens the sockets once. Nobody takes them back there.
    func start() {
        queue.sync {
            guard ports == nil else { return }
            Firewall.beginSockets
            var found: [(SOCKET, UInt16)] = []
            for (family, type) in [(AF_INET, SOCK_DGRAM), (AF_INET6, SOCK_DGRAM), (AF_INET, SOCK_STREAM), (AF_INET6, SOCK_STREAM)] {
                guard let one = Self.listen(family, type) else {
                    NSLog("[linux] cannot open the name server's sockets: \(WSAGetLastError())")
                    found.forEach { closesocket($0.0) }
                    return ilx_set_name_server(0, 0, 0, 0)
                }
                found.append(one)
            }
            for (i, (handle, _)) in found.enumerated() {
                let thread = Thread { if i < 2 { Self.receive(handle) } else { Self.accept(handle) } }
                thread.name = "indium.linux.names"
                thread.start()
            }
            ports = (found[0].1, found[1].1, found[2].1, found[3].1)
            ilx_set_name_server(found[0].1, found[1].1, found[2].1, found[3].1)
        }
    }

    private static func listen(_ family: Int32, _ type: Int32) -> (SOCKET, UInt16)? {
        let handle = socket(family, type, 0)
        guard handle != INVALID_SOCKET else { return nil }
        var address = sockaddr_storage(), length = Int32(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
        address.ss_family = ADDRESS_FAMILY(family)
        withUnsafeMutableBytes(of: &address) {
            // The address is after the family and the port, and in IPv6 after the flow.
            if family == AF_INET { $0.storeBytes(of: UInt32(0x7f00_0001).bigEndian, toByteOffset: 4, as: UInt32.self) } else { $0[8 + 15] = 1 }
        }
        let isOpen = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(handle, $0, length) == 0 && (type == SOCK_DGRAM || WinSDK.listen(handle, 16) == 0) && getsockname(handle, $0, &length) == 0
            }
        }
        guard isOpen else {
            closesocket(handle)
            return nil
        }
        return (handle, withUnsafeBytes(of: &address) { UInt16($0[2]) << 8 | UInt16($0[3]) })
    }

    private static func receive(_ handle: SOCKET) {
        var buffer = [CChar](repeating: 0, count: 4096)
        while true {
            var from = sockaddr_storage(), length = Int32(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(handle, &buffer, Int32(buffer.count), 0, $0, &length) }
            }
            // One who asked is gone, or asked too much: that is said here, of the socket as a whole.
            if count < 0, [WSAECONNRESET, WSAENETRESET, WSAEMSGSIZE].contains(WSAGetLastError()) { continue }
            guard count >= 0 else { return }
            let query = Data(buffer[..<Int(count)].map { UInt8(bitPattern: $0) }), peer = from, size = length
            answer(query, limit: DNSMessage.udpLimit(query), asker: asker(from, tcp: false)) { reply in
                guard let reply else { return }
                var peer = peer
                _ = reply.withUnsafeBytes { bytes in
                    withUnsafePointer(to: &peer) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(handle, bytes.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(bytes.count), 0, $0, size) }
                    }
                }
            }
        }
    }

    private static func accept(_ listener: SOCKET) {
        while true {
            let handle = WinSDK.accept(listener, nil, nil)
            if handle == INVALID_SOCKET {
                if WSAGetLastError() == WSAECONNRESET { continue }
                return
            }
            var wait: DWORD = 15_000
            _ = withUnsafePointer(to: &wait) { $0.withMemoryRebound(to: CChar.self, capacity: 4) { setsockopt(handle, SOL_SOCKET, SO_RCVTIMEO, $0, 4) } }
            Thread.detachNewThread { serve(handle) }
        }
    }

    /// One TCP client: questions with a two-byte length before each, answered in turn.
    private static func serve(_ handle: SOCKET) {
        defer { closesocket(handle) }
        func read(_ count: Int) -> Data? {
            var data = Data(count: count), got = 0
            while got < count {
                let n = data.withUnsafeMutableBytes { Int(recv(handle, ($0.baseAddress! + got).assumingMemoryBound(to: CChar.self), Int32(count - got), 0)) }
                guard n > 0 else { return nil }
                got += n
            }
            return data
        }
        var peer = sockaddr_storage(), length = Int32(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(handle, $0, &length) } }
        let asker = asker(peer, tcp: true)
        while let head = read(2), let query = read(Int(head[0]) << 8 | Int(head[1])) {
            let done = DispatchSemaphore(value: 0)
            let box = Box()
            answer(query, limit: 65535, asker: asker) { box.data = $0; done.signal() }
            done.wait()
            guard let reply = box.data else { return }
            let out = Data([UInt8(reply.count >> 8), UInt8(reply.count & 0xff)]) + reply
            guard out.withUnsafeBytes({ Int(send(handle, $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32($0.count), 0)) }) == out.count else { return }
        }
    }
    #endif

    private final class Box: @unchecked Sendable { var data: Data? }

    // MARK: Answers

    /// The rules of whoever asks, by the port the question came from.
    struct Asker: Sendable {
        var policy: NetworkPolicy?
        var scopes: [Int32] = []
    }

    private static func asker(_ peer: sockaddr_storage, tcp: Bool) -> Asker {
        var peer = peer, mark: UInt32 = 0
        let port = withUnsafeBytes(of: &peer) { UInt16($0[2]) << 8 | UInt16($0[3]) }
        let container = ilx_name_client(tcp ? 1 : 0, port, &mark)
        guard container > 0 else { return Asker(policy: .denyAll) }
        let rules = LinuxBackend.shared.rules(of: container, mark: mark)
        return Asker(policy: rules.policy, scopes: rules.scopes)
    }

    /// Calls back once, with nil for what is not a question.
    static func answer(_ query: Data, limit: Int, asker: Asker = Asker(), firewall: Firewall = .shared, reply: @escaping @Sendable (Data?) -> Void) {
        guard let question = DNSMessage.Question(query) else { return reply(DNSMessage.malformed(query)) }
        let name = question.name.lowercased()
        // The system looks `.local` up with mDNS, which the L3 rules may forbid.
        let multicast = name == "local" || name.hasSuffix(".local")
        if !firewall.allows(name: name) || asker.policy?.mayLookUp(name) == false || (multicast && !firewall.allows(IPAddress("224.0.0.251")!, port: 5353, transport: .udp)) {
            return reply(DNSMessage.reply(to: question, code: .noSuchName, records: [], limit: limit))
        }
        SystemLookup.run(question, multicast: multicast) { code, records in
            // Connections to these addresses count as made to the name.
            if asker.policy?.names(name) == true {
                for record in records where [1, 28].contains(record.type) {
                    guard let address = IPAddress(bytes: Array(record.data)) else { continue }
                    asker.scopes.forEach { address.learn(scope: $0, seconds: Int32(clamping: record.ttl)) }
                }
            }
            reply(DNSMessage.reply(to: question, code: code, records: records, limit: limit))
        }
    }
}
#endif
