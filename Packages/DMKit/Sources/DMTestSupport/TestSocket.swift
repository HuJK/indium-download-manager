import DMCore
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#elseif canImport(Android)
import Android
#endif

/// A TCP socket for the servers of tests, in the words each system has for it.
public struct TestSocket: Sendable {
    #if os(Windows)
    private typealias Handle = SOCKET
    #else
    private typealias Handle = Int32
    #endif
    private let handle: Handle

    private init(_ handle: Handle) { self.handle = handle }

    /// Listens on a free port of 127.0.0.1.
    public static func listening() throws -> (socket: TestSocket, port: UInt16) {
        #if os(Windows)
        Firewall.beginSockets
        let handle = WinSDK.socket(AF_INET, SOCK_STREAM, 0)
        guard handle != INVALID_SOCKET else { throw CocoaError(.featureUnsupported) }
        #else
        #if canImport(Glibc)
        let handle = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let handle = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard handle >= 0 else { throw POSIXError(.EIO) }
        // (On Windows this would let another program take the port over.)
        var yes: Int32 = 1
        setsockopt(handle, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        #endif
        let made = TestSocket(handle)
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = .init(AF_INET)
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else { throw CocoaError(.featureUnsupported) }
        let isListening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(handle, $0, length) == 0 && listen(handle, 64) == 0 && getsockname(handle, $0, &length) == 0 }
        }
        guard isListening else {
            made.close()
            throw CocoaError(.featureUnsupported)
        }
        return (made, UInt16(bigEndian: address.sin_port))
    }

    /// For a program that is told where to listen: one that nobody has. (A number by chance may be another server's, which then answers.)
    public static func freePort() throws -> Int {
        let (socket, port) = try listening()
        socket.close()
        return Int(port)
    }

    /// A client of who listens there on 127.0.0.1. (Closed at once, it may be gone before anybody sees it.)
    static func calling(_ port: UInt16) -> TestSocket {
        #if canImport(Glibc)
        let handle = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let handle = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        let made = TestSocket(handle)
        var address = sockaddr_in()
        address.sin_family = .init(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
        withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = connect(handle, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        return made
    }

    /// The next client; nil: none came, or nobody listens any more.
    public func accepted() -> TestSocket? {
        let client = accept(handle, nil, nil)
        #if os(Windows)
        return client == INVALID_SOCKET ? nil : TestSocket(client)
        #else
        guard client >= 0 else { return nil }
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        return TestSocket(client)
        #endif
    }

    /// What came, up to `most` bytes; nil at the end.
    public func read(_ most: Int = 65536) -> Data? {
        var chunk = [UInt8](repeating: 0, count: most)
        #if os(Windows)
        let count = chunk.withUnsafeMutableBytes { Int(recv(handle, $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32($0.count), 0)) }
        #else
        let count = recv(handle, &chunk, most, 0)
        #endif
        return count > 0 ? Data(chunk[..<count]) : nil
    }

    /// How much of it the connection took; nil: it is over.
    public func write(_ bytes: UnsafeRawBufferPointer) -> Int? {
        #if os(Windows)
        let count = Int(send(handle, bytes.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(bytes.count), 0))
        #elseif canImport(Glibc) || canImport(Android)
        let count = send(handle, bytes.baseAddress!, bytes.count, Int32(MSG_NOSIGNAL))
        #else
        let count = send(handle, bytes.baseAddress!, bytes.count, 0)
        #endif
        return count > 0 ? count : nil
    }

    /// Wakes whoever waits for it.
    public func shutDown() {
        #if os(Windows)
        _ = shutdown(handle, SD_BOTH)
        #else
        _ = shutdown(handle, Int32(SHUT_RDWR))
        #endif
    }

    public func close() {
        #if os(Windows)
        _ = closesocket(handle)
        #else
        closeFile(handle)
        #endif
    }
}

#if !os(Windows)
// Outside the type: there the name is its own.
private func closeFile(_ fd: Int32) { close(fd) }
#endif
