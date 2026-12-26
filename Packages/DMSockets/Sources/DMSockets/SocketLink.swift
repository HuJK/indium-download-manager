import CTLS
import DMCore
import DMSniff
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#elseif os(Windows)
import WinSDK
#endif

enum SocketError: Error, Equatable {
    case system(Int32)
    case noSuchHost, timedOut
    /// The handshake failed, or the server's certificate was refused.
    case tls
}

#if os(Windows)
private let streamsKind = SOCK_STREAM
#else // Windows: Sockets+Windows.swift
private let streamsKind = streams
typealias Socket = Int32
let noSocket: Socket = -1

// Outside the classes: there the names are their own. And glibc has the kinds of sockets as an enumeration.
#if canImport(Glibc)
private let streams = Int32(SOCK_STREAM.rawValue), notWaiting = Int32(SOCK_NONBLOCK.rawValue), ownOnly = Int32(SOCK_CLOEXEC.rawValue)
#else
private let streams = SOCK_STREAM, notWaiting = SOCK_NONBLOCK, ownOnly = SOCK_CLOEXEC
#endif
private func isSocket(_ fd: Socket) -> Bool { fd >= 0 }
private func closeSocket(_ fd: Int32) { _ = close(fd) }
private func acceptSocket(_ fd: Int32) -> Int32 { accept(fd, nil, nil) }
private func isBusy(_ error: Int32) -> Bool { error == EAGAIN || error == EWOULDBLOCK || error == EINTR }
private func lastError() -> Int32 { errno }
private func take(_ fd: Socket, _ room: inout [UInt8]) -> Int { recv(fd, &room, room.count, 0) }
private func send(_ fd: Socket, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { Glue.send(fd, bytes, count) }
private func endWriting(_ fd: Socket) { shutdown(fd, Int32(SHUT_WR)) }
private func makeSocket(_ family: Int32) -> Socket { socket(family, streams | notWaiting | ownOnly, 0) }

/// 0: it stands; nil: it is on its way; else what went wrong.
private func beginConnecting(_ fd: Socket, _ address: addrinfo) -> Int32? {
    #if canImport(Glibc)
    let result = Glibc.connect(fd, address.ai_addr, address.ai_addrlen)
    #else
    let result = Android.connect(fd, address.ai_addr, address.ai_addrlen)
    #endif
    return result == 0 ? 0 : errno == EINPROGRESS ? nil : errno
}

/// Those of them that stand or failed; it waits for one so long.
private func settled(_ tried: [Socket], milliseconds: Int32) -> [(fd: Socket, error: Int32)] {
    var polled = tried.map { pollfd(fd: $0, events: Int16(POLLOUT), revents: 0) }
    guard poll(&polled, nfds_t(polled.count), milliseconds) > 0 else { return [] }
    return polled.filter { $0.revents != 0 }.map { item in
        var error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(item.fd, SOL_SOCKET, SO_ERROR, &error, &size)
        return (item.fd, error)
    }
}

private func hurry(_ fd: Int32) {
    var on: Int32 = 1
    setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
}

/// Tells when a socket can be read or written, while somebody wants to know.
private final class Watch {
    private let source: any DispatchSourceProtocol
    private var isOn = false

    init(_ source: any DispatchSourceProtocol, _ event: @escaping () -> Void, ended: @escaping () -> Void) {
        self.source = source
        source.setEventHandler(handler: event)
        source.setCancelHandler(handler: ended)
    }

    func on() { if !isOn { isOn = true; source.resume() } }
    func off() { if isOn { isOn = false; source.suspend() } }
    /// A source that sleeps may not go.
    func end() { on(); source.cancel() }
}
#endif

/// A TCP connection, with TLS or without.
final class SocketLink: WebProxyLink, @unchecked Sendable {
    private let queue = DispatchQueue(label: "indium.proxy.link")
    /// Where to; nil: a client's, which is there.
    private let target: (host: String, port: UInt16, tls: WebProxyTLS?, patience: Int?)?
    private let authorities: String?, trust: SocketTrust?
    // The rest is touched on `queue` only.
    private var fd: Socket
    private var isClosed = false
    private var tls: OpaquePointer?
    /// Which certificate this end shows.
    private final class Choice {
        private let key: SocketProxyKey, host: String
        init(_ key: SocketProxyKey, _ host: String) { (self.key, self.host) = (key, host) }
        func leaf(for name: String) -> Data? { key.leaf(for: name.isEmpty ? host : name) }
    }
    /// It has to be there as long as `tls`.
    private var choice: Choice?

    private var readable: Watch?
    private var reader: CheckedContinuation<Data?, any Error>?
    private var room = [UInt8](repeating: 0, count: 64 << 10)

    private var writable: Watch?
    private var outbox: [(data: Data, taken: (@Sendable ((any Error)?) -> Void)?)] = []
    /// Of the first one.
    private var sent = 0
    private var isFinishing = false, isDraining = false
    /// While there is something to do that nobody waits for.
    private var keep: SocketLink?

    init(accepted fd: Socket) {
        (self.fd, target, authorities, trust) = (fd, nil, nil, nil)
        hurry(fd)
        watch()
    }

    init(to host: String, port: UInt16, tls: WebProxyTLS?, patience: Int?, authorities: String? = nil, trust: SocketTrust? = nil) {
        (fd, target, self.authorities, self.trust) = (noSocket, (host, port, tls, patience), authorities, trust)
    }

    deinit {
        indium_tls_free(tls)
        if !isClosed { letGo() }
    }

    // MARK: Beginning

    func open() async throws {
        guard let target else { return }
        let fd = try await Connector.connect(to: target.host, port: target.port, patience: target.patience) { [weak self] in
            self.map { link in link.queue.sync { link.isClosed } } ?? true
        }
        let isLate = queue.sync {
            if !isClosed {
                self.fd = fd
                hurry(fd)
                watch()
            }
            return isClosed
        }
        guard !isLate else {
            closeSocket(fd)
            throw CancellationError()
        }
        guard let secure = target.tls else { return }
        do {
            guard let tls = indium_tls_client(secure.host, authorities) else { throw SocketError.tls }
            try await handshake(tls)
            let (chain, problem) = queue.sync { isClosed ? ([], 0) : (certificates(), indium_tls_problem(tls)) }
            guard let leaf = chain.first else { throw SocketError.tls }
            let distrust = if let trust { trust(chain, secure.host) } else { WebProxyDistrust(problem) }
            guard await secure.goesOn(leaf, distrust) else { throw SocketError.tls }
        } catch {
            cancel()
            throw error
        }
    }

    /// A client begins TLS here.
    /// - Parameter host: the one the certificate is for when the client names none (an address has no name).
    func endTLS(_ key: SocketProxyKey, for host: String = "", begun: Data) async throws {
        let choice = Choice(key, host)
        let tls = key.der.withUnsafeBytes { der in
            indium_tls_server(der.bindMemory(to: UInt8.self).baseAddress!, CLong(der.count), { context, host, der, size in
                guard let leaf = Unmanaged<Choice>.fromOpaque(context!).takeUnretainedValue().leaf(for: String(cString: host)), leaf.count <= Int(size) else { return 0 }
                leaf.copyBytes(to: der, count: leaf.count)
                return Int32(leaf.count)
            }, Unmanaged.passUnretained(choice).toOpaque())
        }
        guard let tls else { throw SocketError.tls }
        queue.sync { self.choice = choice }
        if !begun.isEmpty { _ = begun.withUnsafeBytes { indium_tls_give(tls, $0.baseAddress!, Int32($0.count)) } }
        try await handshake(tls)
    }

    private func handshake(_ tls: OpaquePointer) async throws {
        let isLate = queue.sync {
            if !isClosed { self.tls = tls }
            return isClosed
        }
        guard !isLate else {
            indium_tls_free(tls)
            throw CancellationError()
        }
        // A server that takes connections and then says nothing.
        let late = DispatchWorkItem { [weak self] in self?.end(SocketError.timedOut) }
        queue.asyncAfter(deadline: .now() + 60, execute: late)
        defer { late.cancel() }
        while true {
            let state = queue.sync { () -> Int32 in
                guard !isClosed else { return Int32(INDIUM_TLS_FAILED) }
                defer { flush() }
                return indium_tls_handshake(tls)
            }
            if state == 1 { return }
            guard state == Int32(INDIUM_TLS_MORE), let more = try await raw() else { throw SocketError.tls }
            queue.sync { give(more) }
        }
    }

    /// What the server sent (DER), its own first. On `queue`.
    private func certificates() -> [Data] {
        guard let tls else { return [] }
        var all: [Data] = [], der = [UInt8](repeating: 0, count: 64 << 10)
        while all.count < 16 {
            let length = indium_tls_certificate(tls, Int32(all.count), &der, Int32(der.count))
            guard length > 0 else { break }
            all.append(Data(der.prefix(Int(length))))
        }
        return all
    }

    // MARK: Reading

    func receive() async throws -> Data? {
        while true {
            // What is here already, unpacked.
            let next = queue.sync { () -> (state: Int32, data: Data)? in
                guard let tls, !isClosed else { return nil }
                defer { flush() }
                let count = indium_tls_read(tls, &room, Int32(room.count))
                return (count, count > 0 ? Data(room.prefix(Int(count))) : Data())
            }
            guard let next else { return try await raw() }
            if next.state > 0 { return next.data }
            if next.state == Int32(INDIUM_TLS_ENDED) { return nil }
            guard next.state == Int32(INDIUM_TLS_MORE) else { throw SocketError.tls }
            // Many servers close without saying so in TLS first.
            guard let more = try await raw() else { return nil }
            queue.sync { give(more) }
        }
    }

    /// On `queue`.
    private func give(_ data: Data) {
        guard let tls, !isClosed, !data.isEmpty else { return }
        _ = data.withUnsafeBytes { indium_tls_give(tls, $0.baseAddress!, Int32($0.count)) }
    }

    /// The next bytes of the socket.
    private func raw() async throws -> Data? {
        try await withCheckedThrowingContinuation { done in
            queue.async {
                guard !self.isClosed else { return done.resume(throwing: CancellationError()) }
                self.reader = done
                self.pull()
            }
        }
    }

    /// Something can be read, or somebody wants to.
    private func pull() {
        guard !isClosed else { return }
        guard reader != nil || isDraining else {
            readable?.off()
            return
        }
        while true {
            let count = take(fd, &room)
            if count < 0, isBusy(lastError()) {
                readable?.on()
                return
            }
            guard let reader else {
                // Nobody reads what still comes after the end.
                if count > 0 { continue }
                return end(nil)
            }
            self.reader = nil
            readable?.off()
            if count > 0 { reader.resume(returning: Data(room.prefix(count))) }
            else if count == 0 { reader.resume(returning: nil) }
            else { reader.resume(throwing: SocketError.system(lastError())) }
            if isDraining, count <= 0 { end(nil) }
            return
        }
    }

    // MARK: Writing

    func send(_ data: Data, _ taken: (@Sendable ((any Error)?) -> Void)?) {
        queue.async {
            guard !self.isClosed, !self.isFinishing else { return taken?(SocketError.system(EPIPE)) ?? () }
            guard let tls = self.tls else { return self.post(data, taken) }
            let isWritten = data.isEmpty || data.withUnsafeBytes { indium_tls_write(tls, $0.baseAddress!, Int32($0.count)) } == 1
            guard isWritten else {
                taken?(SocketError.tls)
                return self.end(SocketError.tls)
            }
            self.flush(taken)
        }
    }

    /// Sends what TLS has for the other end.
    private func flush(_ taken: (@Sendable ((any Error)?) -> Void)? = nil) {
        guard let tls, !isClosed else { return taken?(SocketError.system(EPIPE)) ?? () }
        var out = Data()
        while true {
            let count = indium_tls_take(tls, &room, Int32(room.count))
            guard count > 0 else { break }
            out.append(contentsOf: room.prefix(Int(count)))
        }
        if !out.isEmpty || taken != nil { post(out, taken) }
    }

    private func post(_ data: Data, _ taken: (@Sendable ((any Error)?) -> Void)?) {
        outbox.append((data, taken))
        if outbox.count == 1 { push() }
    }

    private func push() {
        while let next = outbox.first, !isClosed {
            if sent < next.data.count {
                let count = next.data.withUnsafeBytes { DMSockets.send(fd, $0.baseAddress! + sent, $0.count - sent) }
                if count < 0 {
                    let error = lastError()
                    if isBusy(error) { writable?.on() } else { end(SocketError.system(error)) }
                    return
                }
                sent += count
                if sent < next.data.count { continue }
            }
            sent = 0
            outbox.removeFirst()
            next.taken?(nil)
        }
        guard !isClosed else { return }
        writable?.off()
        if isFinishing, !isDraining {
            // What the other end still sends is read and dropped for a moment: closed with something unread, the system
            // would throw away what we wrote last.
            isDraining = true
            endWriting(fd)
            queue.asyncAfter(deadline: .now() + 2) { self.end(nil) }
            pull()
        }
    }

    // MARK: The end

    func finish() {
        queue.async {
            guard !self.isClosed, !self.isFinishing else { return }
            if let tls = self.tls {
                indium_tls_end(tls)
                self.flush()
            }
            guard !self.isClosed else { return }
            self.isFinishing = true
            self.keep = self
            if self.outbox.isEmpty { self.push() }
        }
    }

    func cancel() { queue.async { self.end(nil) } }

    /// On `queue`.
    private func end(_ error: (any Error)?) {
        guard !isClosed else { return }
        isClosed = true
        if isSocket(fd) {
            endWriting(fd)
            // As in `push`: what is here already.
            for _ in 0..<16 where take(fd, &room) <= 0 { break }
        }
        letGo()
        let (reader, outbox) = (self.reader, self.outbox)
        (self.reader, self.outbox) = (nil, [])
        reader?.resume(throwing: error ?? CancellationError())
        outbox.forEach { $0.taken?(error ?? SocketError.system(ECANCELED)) }
        keep = nil
    }

    private func watch() {
        let fd = fd, both = DispatchGroup()
        both.enter()
        both.enter()
        #if os(Windows)
        readable = Watch(fd, writes: false, on: queue, { [weak self] in self?.pull() }, ended: { both.leave() })
        writable = Watch(fd, writes: true, on: queue, { [weak self] in self?.push() }, ended: { both.leave() })
        #else
        readable = Watch(DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue), { [weak self] in self?.pull() }, ended: { both.leave() })
        writable = Watch(DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue), { [weak self] in self?.push() }, ended: { both.leave() })
        #endif
        // The number may be another's as soon as it is closed: not while somebody watches it.
        both.notify(queue: queue) { closeSocket(fd) }
    }

    private func letGo() {
        readable?.end()
        writable?.end()
        (readable, writable) = (nil, nil)
    }
}

#if !os(Windows)
private enum Glue {
    static func send(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Glibc)
        Glibc.send(fd, bytes, count, Int32(MSG_NOSIGNAL))
        #else
        Android.send(fd, bytes, count, MSG_NOSIGNAL)
        #endif
    }
}

#endif

extension WebProxyDistrust {
    /// Nil: trusted.
    init?(_ problem: Int32) {
        switch Int(problem) {
        case INDIUM_TLS_TRUSTED: return nil
        case INDIUM_TLS_EXPIRED: self = .expired
        case INDIUM_TLS_NOT_YET: self = .notYetValid
        case INDIUM_TLS_WRONG_HOST: self = .wrongHost
        case INDIUM_TLS_REVOKED: self = .revoked
        default: self = .untrusted
        }
    }
}

// MARK: Connecting

/// Looks a name up and connects to whichever of its addresses answers first (RFC 8305), on a thread of its own: the system
/// waits for name servers in no other way.
private enum Connector {
    static func connect(to host: String, port: UInt16, patience: Int?, isOver: @escaping @Sendable () -> Bool) async throws -> Socket {
        try await withCheckedThrowingContinuation { done in
            let thread = Thread { done.resume(with: Result { try connect(host, port, Double(patience ?? 60), isOver) }) }
            thread.name = "indium.proxy.connect"
            thread.start()
        }
    }

    private static func connect(_ host: String, _ port: UInt16, _ patience: Double, _ isOver: () -> Bool) throws -> Socket {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = Int32(streamsKind)
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard getaddrinfo(bare, String(port), &hints, &list) == 0, list != nil else { throw SocketError.noSuchHost }
        defer { freeaddrinfo(list) }
        var waiting = Array(sequence(first: list!, next: { $0.pointee.ai_next }))
        // One of each kind in turn, as the first kind may lead nowhere.
        if let first = waiting.first?.pointee.ai_family {
            let same = waiting.filter { $0.pointee.ai_family == first }, others = waiting.filter { $0.pointee.ai_family != first }
            waiting = (0..<max(same.count, others.count)).flatMap { i in [same, others].compactMap { $0.indices.contains(i) ? $0[i] : nil } }
        }

        var tried: [Socket] = [], failure = SocketError.timedOut
        defer { tried.forEach(closeSocket) }
        let end = Date().addingTimeInterval(patience)
        var nextAt = Date()
        while Date() < end {
            if isOver() { throw CancellationError() }
            if !waiting.isEmpty, tried.isEmpty || Date() >= nextAt {
                let address = waiting.removeFirst().pointee
                nextAt = Date().addingTimeInterval(0.25)
                let fd = makeSocket(address.ai_family)
                guard isSocket(fd) else {
                    failure = .system(lastError())
                    continue
                }
                if let error = beginConnecting(fd, address) {
                    if error == 0 { return fd }
                    failure = .system(error)
                    closeSocket(fd)
                    continue
                }
                tried.append(fd)
            }
            if tried.isEmpty {
                if waiting.isEmpty { throw failure }
                continue
            }
            // Now and then a look whether anybody still wants it.
            let pause = min(waiting.isEmpty ? 0.2 : max(0.01, nextAt.timeIntervalSinceNow), 0.2)
            for (fd, error) in settled(tried, milliseconds: Int32(pause * 1000)) {
                tried.removeAll { $0 == fd }
                if error == 0 { return fd }
                closeSocket(fd)
                failure = .system(error)
                nextAt = Date()
            }
        }
        throw failure
    }
}

// MARK: Listening

#if !os(Windows)
/// Takes connections on loopback.
final class SocketListener: WebProxyListener, @unchecked Sendable {
    let port: UInt16
    var ports: [UInt16] { [port] }
    private let queue = DispatchQueue(label: "indium.proxy.listener")
    private let source: any DispatchSourceRead

    init(_ accept: @escaping @Sendable (any WebProxyLink) -> Void, failed: @escaping @Sendable () -> Void) throws {
        let fd = socket(AF_INET, streams | notWaiting | ownOnly, 0)
        guard fd >= 0 else { throw SocketError.system(errno) }
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(UInt32(0x7f00_0001).bigEndian)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && listen(fd, 128) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        guard result else {
            defer { closeSocket(fd) }
            throw SocketError.system(errno)
        }
        port = UInt16(bigEndian: address.sin_port)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler { closeSocket(fd) }
        source.setEventHandler { [source, queue] in
            while true {
                let client = acceptSocket(fd)
                if client >= 0 {
                    _ = fcntl(client, F_SETFL, O_NONBLOCK)
                    _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                    accept(SocketLink(accepted: client))
                    continue
                }
                switch errno {
                case EAGAIN, EWOULDBLOCK: return
                case EINTR, ECONNABORTED: continue
                case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                    // There is one again once others are closed.
                    source.suspend()
                    queue.asyncAfter(deadline: .now() + 0.2) { source.resume() }
                    return
                default:
                    source.cancel()
                    return failed()
                }
            }
        }
        source.resume()
    }

    deinit { source.cancel() }
    func stop() { source.cancel() }
}
#endif
