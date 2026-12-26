import DMSniff
import Foundation
#if canImport(Android)
import Android
#elseif canImport(Glibc)
import Glibc
#endif

/// Why there is no connection.
public enum SocketFailure: Error, Equatable {
    case noSuchHost
    case system(Int32)
    /// TLS did not come about, or somebody said no to the certificate.
    case tls
}

/// A TCP connection that is open. Everything happens on a queue of its own.
final class SocketConnection: WebProxyConnection, @unchecked Sendable {
    private let fd: Int32
    private let queue = DispatchQueue(label: "indium.socket")
    // On `queue`.
    private var readable: (any DispatchSourceRead)?, writable: (any DispatchSourceWrite)?
    private var isReading = false, isWriting = false
    private var reader: CheckedContinuation<Data, any Error>?
    private var out: [(data: Data, sent: Int, done: CheckedContinuation<Void, any Error>?)] = []
    private var isFinishing = false, isClosed = false
    private var hears: [@Sendable () -> Void] = []
    private var room = [UInt8](repeating: 0, count: 64 << 10)

    /// It has the socket from now on.
    init(_ fd: Int32) {
        self.fd = fd
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        let readable = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue), writable = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        // The socket goes when both sources have let go of it.
        let left = DispatchGroup()
        left.enter()
        left.enter()
        readable.setCancelHandler { left.leave() }
        writable.setCancelHandler { left.leave() }
        left.notify(queue: queue) { closeSocket(fd) }
        readable.setEventHandler { [weak self] in self?.read() }
        writable.setEventHandler { [weak self] in self?.push() }
        (self.readable, self.writable) = (readable, writable)
    }

    deinit { end() }

    /// Lets go of the socket. A source that waits cannot be cancelled.
    private func end() {
        guard let readable, let writable else { return }
        readable.cancel()
        writable.cancel()
        if !isReading { readable.resume() }
        if !isWriting { writable.resume() }
        (self.readable, self.writable) = (nil, nil)
    }

    private func shut(_ error: (any Error)? = nil) {
        guard !isClosed else { return }
        isClosed = true
        _ = shutdown(fd, Int32(SHUT_RDWR))
        end()
        let why = error ?? CancellationError()
        reader?.resume(throwing: why)
        reader = nil
        out.forEach { $0.done?.resume(throwing: why) }
        out = []
        hears.forEach { $0() }
        hears = []
    }

    func whenClosed(_ heard: @escaping @Sendable () -> Void) {
        queue.async { if self.isClosed { heard() } else { self.hears.append(heard) } }
    }

    func close() { queue.async { self.shut() } }

    // MARK: Reading

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data, any Error>) in
            queue.async {
                guard !self.isClosed else { return done.resume(throwing: CancellationError()) }
                self.reader = done
                self.read()
            }
        }
    }

    private func read() {
        guard let reader else { return wait(reading: false) }
        let n = recv(fd, &room, room.count, 0)
        if n < 0 {
            if [EAGAIN, EWOULDBLOCK, EINTR].contains(errno) { return wait(reading: true) }
            return shut(SocketFailure.system(errno))
        }
        self.reader = nil
        wait(reading: false)
        // Nothing: the other side has ended it. What it still waits for can be sent.
        reader.resume(returning: Data(room[0..<n]))
    }

    private func wait(reading on: Bool) {
        guard on != isReading, let readable else { return }
        isReading = on
        if on { readable.resume() } else { readable.suspend() }
    }

    // MARK: Writing

    func write(_ data: Data) { queue.async { self.add(data, nil) } }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in queue.async { self.add(data, done) } }
    }

    func finish() {
        queue.async {
            self.isFinishing = true
            self.push()
        }
    }

    private func add(_ data: Data, _ done: CheckedContinuation<Void, any Error>?) {
        guard !isClosed, !isFinishing else {
            done?.resume(throwing: CancellationError())
            return
        }
        out.append((data, 0, done))
        if !isWriting { push() }
    }

    private func push() {
        while !isClosed, let first = out.first {
            let n = first.data.withUnsafeBytes { bytes in
                bytes.count == first.sent ? 0 : sendSome(fd, bytes.baseAddress! + first.sent, bytes.count - first.sent)
            }
            if n < 0 {
                if [EAGAIN, EWOULDBLOCK, EINTR].contains(errno) { return wait(writing: true) }
                return shut(SocketFailure.system(errno))
            }
            out[0].sent += n
            if out[0].sent == first.data.count { out.removeFirst().done?.resume() }
        }
        guard !isClosed else { return }
        wait(writing: false)
        if isFinishing {
            // The other side reads to the end before it is closed (closing with something unread would break it off).
            _ = shutdown(fd, Int32(SHUT_WR))
            queue.asyncAfter(deadline: .now() + 2) { self.shut() }
        }
    }

    private func wait(writing on: Bool) {
        guard on != isWriting, let writable else { return }
        isWriting = on
        if on { writable.resume() } else { writable.suspend() }
    }
}

// Outside of the class: there the names are its own.
func closeSocket(_ fd: Int32) { _ = close(fd) }
private func sendSome(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { send(fd, bytes, count, Int32(MSG_NOSIGNAL)) }

enum Sockets {
    #if canImport(Glibc)
    private static let stream = Int32(SOCK_STREAM.rawValue)
    #else
    private static let stream = Int32(SOCK_STREAM)
    #endif

    /// Listens on loopback, on a port the system picks.
    static func listen() throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, stream | Int32(O_CLOEXEC), 0)
        guard fd >= 0 else { throw SocketFailure.system(errno) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(UInt32(0x7f00_0001).bigEndian)
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let good = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
            bind(fd, address, size) == 0 && Self.begin(fd) == 0 && getsockname(fd, address, &size) == 0
        } }
        guard good else {
            defer { closeSocket(fd) }
            throw SocketFailure.system(errno)
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    private static func begin(_ fd: Int32) -> Int32 { Self.system(listen: fd) }
    private static func system(listen fd: Int32) -> Int32 {
        #if canImport(Android)
        Android.listen(fd, 128)
        #else
        Glibc.listen(fd, 128)
        #endif
    }

    /// Connects, one address after another; at most `seconds` for each. It waits: not on a queue others need.
    static func connect(_ host: String, port: UInt16, seconds: Int) throws -> Int32 {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = stream
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let list else { throw SocketFailure.noSuchHost }
        defer { freeaddrinfo(list) }
        var failure = SocketFailure.noSuchHost
        for at in sequence(first: list, next: { $0.pointee.ai_next }) {
            let it = at.pointee, fd = socket(it.ai_family, stream | Int32(O_CLOEXEC), 0)
            guard fd >= 0 else { failure = .system(errno); continue }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            if begin(fd, it) == 0 { return fd }
            if errno == EINPROGRESS {
                var wait = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0), error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
                let n = poll(&wait, 1, Int32(seconds * 1000))
                if n > 0, getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 { return fd }
                failure = .system(n == 0 ? ETIMEDOUT : error)
            } else {
                failure = .system(errno)
            }
            closeSocket(fd)
        }
        throw failure
    }

    private static func begin(_ fd: Int32, _ info: addrinfo) -> Int32 {
        #if canImport(Android)
        Android.connect(fd, info.ai_addr!, info.ai_addrlen)
        #else
        Glibc.connect(fd, info.ai_addr!, info.ai_addrlen)
        #endif
    }
}
