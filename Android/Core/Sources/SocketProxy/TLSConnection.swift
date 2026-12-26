import CIndiumTLS
import DMSniff
import Foundation

/// TLS over another connection.
final class TLSConnection: WebProxyConnection, @unchecked Sendable {
    private let tls: OpaquePointer
    private let inner: any WebProxyConnection
    /// Of `tls`, and so that what it makes goes out in order.
    private let lock = NSLock()

    /// Has to be there as long as `tls` may ask for it.
    private let key: ProxyKey?

    private init(_ tls: OpaquePointer, _ inner: any WebProxyConnection, _ key: ProxyKey? = nil) { (self.tls, self.inner, self.key) = (tls, inner, key) }
    deinit { indium_tls_free(tls) }

    /// - Parameter judge: whether to go on, asked before anything is sent.
    static func client(_ inner: any WebProxyConnection, name: String, trust: @Sendable ([Data], String) -> WebProxyDistrust?, judge: WebProxyJudge) async throws -> TLSConnection {
        guard let tls = indium_tls_client(name) else { throw SocketFailure.tls }
        let it = TLSConnection(tls, inner)
        try await it.shake(Data())
        let chain = it.certificates
        guard await judge(chain.first, trust(chain, name)) else {
            inner.close()
            throw SocketFailure.tls
        }
        return it
    }

    static func server(_ inner: any WebProxyConnection, beginning: Data, key: ProxyKey) async throws -> TLSConnection {
        let context = Unmanaged.passUnretained(key).toOpaque()
        let tls = indium_tls_server({ context, tls, host in
            let key = Unmanaged<ProxyKey>.fromOpaque(context!).takeUnretainedValue(), name = String(cString: host)
            guard let leaf = key.leaf(for: name.isEmpty ? "localhost" : name) else { return }
            _ = leaf.withUnsafeBytes { leaf in key.privateKey.withUnsafeBytes { key in
                indium_tls_identity(tls, leaf.bindMemory(to: UInt8.self).baseAddress!, leaf.count, key.bindMemory(to: UInt8.self).baseAddress!, key.count)
            } }
        }, context)
        guard let tls else { throw SocketFailure.tls }
        let it = TLSConnection(tls, inner, key)
        try await it.shake(beginning)
        return it
    }

    private func shake(_ beginning: Data) async throws {
        feed(beginning)
        while true {
            let state = lock.withLock { () -> Int32 in
                let state = indium_tls_handshake(tls)
                flush()
                return state
            }
            if state == 1 { return }
            guard state == 0 else { throw SocketFailure.tls }
            let more = try await inner.receive()
            guard !more.isEmpty else { throw SocketFailure.tls }
            feed(more)
        }
    }

    private var certificates: [Data] {
        lock.withLock {
            (0..<16).lazy.map { [tls] index -> Data? in
                var bytes: UnsafePointer<UInt8>?
                let size = indium_tls_certificate(tls, index, &bytes)
                return size > 0 ? Data(bytes: bytes!, count: size) : nil
            }.prefix { $0 != nil }.compactMap { $0 }
        }
    }

    private func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.withLock { data.withUnsafeBytes { indium_tls_feed(tls, $0.baseAddress!, $0.count) } }
    }

    /// What TLS wants to send. With the lock.
    private func pull() -> Data {
        var all = Data(), room = [UInt8](repeating: 0, count: 17 << 10)
        while true {
            let n = indium_tls_pull(tls, &room, room.count)
            if n == 0 { return all }
            all.append(contentsOf: room[0..<n])
        }
    }

    private func flush() {
        let data = pull()
        if !data.isEmpty { inner.write(data) }
    }

    func receive() async throws -> Data {
        while true {
            let (data, state) = lock.withLock { () -> (Data, Int32) in
                var data = Data(), room = [UInt8](repeating: 0, count: 64 << 10), state: Int32 = 0
                // All there is, in one go.
                while data.count < 256 << 10 {
                    state = indium_tls_read(tls, &room, Int32(room.count))
                    guard state > 0 else { break }
                    data.append(contentsOf: room[0..<Int(state)])
                }
                flush()
                return (data, state)
            }
            if !data.isEmpty { return data }
            if state == -1 { return Data() }
            guard state == 0 else { throw SocketFailure.tls }
            let more = try await inner.receive()
            // Many servers just close it: as browsers do, that is an end like another.
            if more.isEmpty { return Data() }
            feed(more)
        }
    }

    /// The bytes for the other connection, which are in the order of the calls when `then` runs.
    private func seal(_ data: Data, _ then: (Data) -> Void) {
        lock.withLock {
            guard !data.isEmpty else { return }
            _ = data.withUnsafeBytes { indium_tls_write(tls, $0.baseAddress!, $0.count) }
            then(pull())
        }
    }

    func write(_ data: Data) { seal(data) { inner.write($0) } }

    func send(_ data: Data) async throws {
        var sealed = Data()
        // One caller at a time sends and waits (`WebProxyStream`).
        seal(data) { sealed = $0 }
        try await inner.send(sealed)
    }

    func finish() {
        lock.withLock {
            indium_tls_end(tls)
            flush()
        }
        inner.finish()
    }

    func close() { inner.close() }
    func whenClosed(_ heard: @escaping @Sendable () -> Void) { inner.whenClosed(heard) }
}
