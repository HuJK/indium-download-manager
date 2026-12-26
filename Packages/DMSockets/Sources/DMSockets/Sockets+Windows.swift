#if os(Windows)
import DMSniff
import Foundation
import WinSDK

/// What `SocketLink` asks of the system, in Windows' words.
typealias Socket = SOCKET
let noSocket = INVALID_SOCKET

private let begun: Void = {
    var data = WSADATA()
    WSAStartup(0x0202, &data)
}()

func isSocket(_ fd: Socket) -> Bool { fd != INVALID_SOCKET }
func closeSocket(_ fd: Socket) { _ = closesocket(fd) }

/// What went wrong last on this thread; what others ask about in the numbers of C.
func lastError() -> Int32 {
    let error = WSAGetLastError()
    return error == WSAETIMEDOUT ? ETIMEDOUT : error
}
func isBusy(_ error: Int32) -> Bool { error == WSAEWOULDBLOCK || error == WSAEINTR }

/// For TCP: it never waits, and no other program gets it. `noSocket`: there is none.
func makeSocket(_ family: Int32) -> Socket {
    _ = begun
    let fd = WSASocketW(family, SOCK_STREAM, Int32(IPPROTO_TCP.rawValue), nil, 0, DWORD(WSA_FLAG_OVERLAPPED) | DWORD(WSA_FLAG_NO_HANDLE_INHERIT))
    if isSocket(fd) { stopWaiting(fd) }
    return fd
}
private func stopWaiting(_ fd: Socket) {
    var on: u_long = 1
    ioctlsocket(fd, Int32(bitPattern: 0x8004_667E) /* FIONBIO */, &on)
}

func hurry(_ fd: Socket) {
    var on: Int32 = 1
    withUnsafeBytes(of: &on) { _ = setsockopt(fd, Int32(IPPROTO_TCP.rawValue), TCP_NODELAY, $0.bindMemory(to: CChar.self).baseAddress!, Int32($0.count)) }
}

func take(_ fd: Socket, _ room: inout [UInt8]) -> Int {
    room.withUnsafeMutableBytes { Int(recv(fd, $0.bindMemory(to: CChar.self).baseAddress!, Int32($0.count), 0)) }
}
func send(_ fd: Socket, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { Int(WinSDK.send(fd, bytes.assumingMemoryBound(to: CChar.self), Int32(clamping: count), 0)) }
func endWriting(_ fd: Socket) { _ = shutdown(fd, SD_SEND) }

/// 0: it stands; nil: it is on its way; else what went wrong.
func beginConnecting(_ fd: Socket, _ address: addrinfo) -> Int32? {
    if connect(fd, address.ai_addr, Int32(address.ai_addrlen)) == 0 { return 0 }
    let error = lastError()
    return error == WSAEWOULDBLOCK ? nil : error
}

/// Those of them that stand or failed; it waits for one so long.
func settled(_ tried: [Socket], milliseconds: Int32) -> [(fd: Socket, error: Int32)] {
    var polled = tried.map { WSAPOLLFD(fd: $0, events: Int16(POLLWRNORM), revents: 0) }
    guard WSAPoll(&polled, ULONG(polled.count), milliseconds) > 0 else { return [] }
    return polled.filter { $0.revents != 0 }.map { item in
        var error: Int32 = 0, size = Int32(MemoryLayout<Int32>.size)
        withUnsafeMutableBytes(of: &error) { _ = getsockopt(item.fd, SOL_SOCKET, SO_ERROR, $0.bindMemory(to: CChar.self).baseAddress!, &size) }
        return (item.fd, error == 0 && Int32(item.revents) & (POLLERR | POLLHUP | POLLNVAL) != 0 ? WSAECONNREFUSED : error)
    }
}

/// Waits on a thread of its own until sockets can be read or written.
private final class Poller: @unchecked Sendable {
    static let shared = Poller()
    private let lock = NSLock()
    private var waiting: [ObjectIdentifier: Watch] = [:]
    /// It wakes the thread: a socket for datagrams that talks to itself, and that nobody else can send to.
    private let bell: SOCKET

    private init() {
        _ = begun
        bell = WSASocketW(AF_INET, SOCK_DGRAM, Int32(IPPROTO_UDP.rawValue), nil, 0, DWORD(WSA_FLAG_OVERLAPPED) | DWORD(WSA_FLAG_NO_HANDLE_INHERIT))
        var address = sockaddr_in(), length = Int32(MemoryLayout<sockaddr_in>.size)
        address.sin_family = ADDRESS_FAMILY(AF_INET)
        address.sin_addr.S_un.S_addr = UInt32(0x7f00_0001).bigEndian
        let isThere = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(bell, $0, length) == 0 && getsockname(bell, $0, &length) == 0 && connect(bell, $0, length) == 0 }
        }
        precondition(isThere, "no loopback")
        stopWaiting(bell)
        let thread = Thread { [unowned self] in while true { round() } }
        thread.name = "indium.proxy.poll"
        thread.start()
    }

    func wait(for watch: Watch) {
        lock.withLock { waiting[ObjectIdentifier(watch)] = watch }
        var word: CChar = 1
        _ = WinSDK.send(bell, &word, 1, 0)
    }
    func leave(_ watch: Watch) { lock.withLock { waiting[ObjectIdentifier(watch)] = nil } }

    private func round() {
        let watches = lock.withLock { Array(waiting.values) }
        var polled = [WSAPOLLFD(fd: bell, events: Int16(POLLRDNORM), revents: 0)] + watches.map { WSAPOLLFD(fd: $0.fd, events: Int16($0.writes ? POLLWRNORM : POLLRDNORM), revents: 0) }
        guard WSAPoll(&polled, ULONG(polled.count), -1) > 0 else { return Thread.sleep(forTimeInterval: 0.01) }
        if polled[0].revents != 0 {
            var words = [CChar](repeating: 0, count: 64)
            while recv(bell, &words, Int32(words.count), 0) > 0 {}
        }
        for (watch, item) in zip(watches, polled.dropFirst()) where item.revents != 0 {
            // Once: it asks again when it has seen to it.
            if lock.withLock({ waiting.removeValue(forKey: ObjectIdentifier(watch)) }) != nil { watch.fire() }
        }
    }
}

/// Tells when a socket can be read or written, while somebody wants to know.
final class Watch: @unchecked Sendable {
    fileprivate let fd: Socket, writes: Bool
    private let queue: DispatchQueue, event: () -> Void, ended: () -> Void
    private let lock = NSLock()
    private var isOn = false

    init(_ fd: Socket, writes: Bool, on queue: DispatchQueue, _ event: @escaping () -> Void, ended: @escaping () -> Void) {
        (self.fd, self.writes, self.queue, self.event, self.ended) = (fd, writes, queue, event, ended)
    }

    /// Whether it was the other way before.
    private func turn(_ on: Bool) -> Bool {
        lock.withLock {
            defer { isOn = on }
            return isOn != on
        }
    }

    func on() { if turn(true) { Poller.shared.wait(for: self) } }
    func off() { if turn(false) { Poller.shared.leave(self) } }
    func end() {
        off()
        queue.async(execute: ended)
    }

    fileprivate func fire() {
        queue.async { [self] in
            guard lock.withLock({ isOn }) else { return }
            event()
            if lock.withLock({ isOn }) { Poller.shared.wait(for: self) }
        }
    }
}

/// Takes connections on loopback.
final class SocketListener: WebProxyListener, @unchecked Sendable {
    let port: UInt16
    var ports: [UInt16] { [port] }
    private let lock = NSLock()
    private var fd: Socket?

    init(_ accept: @escaping @Sendable (any WebProxyLink) -> Void, failed: @escaping @Sendable () -> Void) throws {
        _ = begun
        let fd = WSASocketW(AF_INET, SOCK_STREAM, Int32(IPPROTO_TCP.rawValue), nil, 0, DWORD(WSA_FLAG_OVERLAPPED) | DWORD(WSA_FLAG_NO_HANDLE_INHERIT))
        guard isSocket(fd) else { throw SocketError.system(lastError()) }
        // Else another program could take the port over.
        var on: Int32 = 1
        withUnsafeBytes(of: &on) { _ = setsockopt(fd, SOL_SOCKET, ~SO_REUSEADDR /* SO_EXCLUSIVEADDRUSE */, $0.bindMemory(to: CChar.self).baseAddress!, Int32($0.count)) }
        var address = sockaddr_in(), length = Int32(MemoryLayout<sockaddr_in>.size)
        address.sin_family = ADDRESS_FAMILY(AF_INET)
        address.sin_addr.S_un.S_addr = UInt32(0x7f00_0001).bigEndian
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && listen(fd, 128) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        guard result else {
            defer { closeSocket(fd) }
            throw SocketError.system(lastError())
        }
        port = UInt16(bigEndian: address.sin_port)
        self.fd = fd
        let thread = Thread { [weak self] in
            while true {
                let client = WinSDK.accept(fd, nil, nil)
                if isSocket(client) {
                    SetHandleInformation(HANDLE(bitPattern: UInt(client)), DWORD(HANDLE_FLAG_INHERIT), 0)
                    stopWaiting(client)
                    accept(SocketLink(accepted: client))
                    continue
                }
                switch WSAGetLastError() {
                case WSAEINTR where self?.isOpen == true, WSAECONNRESET: continue
                // There is one again once others are closed.
                case WSAEMFILE, WSAENOBUFS: Thread.sleep(forTimeInterval: 0.2)
                default:
                    if self?.isOpen == true { failed() }
                    return
                }
            }
        }
        thread.name = "indium.proxy.listener"
        thread.start()
    }

    private var isOpen: Bool { lock.withLock { fd != nil } }

    deinit { stop() }
    /// Who waits for a client hears of it.
    func stop() {
        let fd = lock.withLock { () -> Socket? in
            defer { self.fd = nil }
            return self.fd
        }
        if let fd { closeSocket(fd) }
    }
}
#endif
