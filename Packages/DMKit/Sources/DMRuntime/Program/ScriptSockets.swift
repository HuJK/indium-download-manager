import DMCore
import Foundation

/// Makes sockets for programs that have none of their own (`indium.net`). `HostSockets` in DMWasm; the app passes it on.
public protocol SocketCore: Sendable {
    /// For one program: closing it closes all it has.
    func open() -> any SocketSession
}

/// The functions of `indium_net_ask` (Wasm/include/indium_wasm.h).
public protocol SocketSession: AnyObject, Sendable {
    func ask(_ method: String, _ params: JSHostValue, _ data: Data) async throws -> (JSHostValue, Data)
    func close()
}

/// `indium.net`: a script's raw sockets, held to the firewall (`ProgramSockets`), with files of its folder.
final class ScriptSockets: @unchecked Sendable {
    private let calls: ProgramCalls
    private let core: (any SocketCore)?
    /// A daemon's own; without a task it is that one's.
    private let folder: URL?
    private let lock = NSLock()
    private var session: (any SocketSession)?

    init(_ calls: ProgramCalls, core: (any SocketCore)?, folder: URL?) {
        self.calls = calls
        self.core = core
        self.folder = folder
    }

    deinit { session?.close() }

    private func open() throws -> any SocketSession {
        guard let core else { throw JSHostError("NotSupportedError", "there are no sockets on this platform") }
        return lock.withLock {
            let session = session ?? core.open()
            self.session = session
            return session
        }
    }

    /// `{ method, params, data?, task? }` gives `[answer, data]`.
    func call(_ args: JSHostValue) async throws -> JSHostValue {
        let method = args["method"]?.stringValue ?? "", task = args["task"]?.stringValue.flatMap(UUID.init(uuidString:))
        let params = args["params"] ?? .null, data = args["data"]?.stringValue.flatMap { Data(base64Encoded: $0) } ?? Data()
        let allowed = calls.sockets, session = try open()
        try allowed.declared()
        func done(_ answer: (JSHostValue, Data)) -> JSHostValue { [answer.0, .string(answer.1.base64EncodedString())] }
        func refused(_ target: String) -> JSHostError { JSHostError("NotAllowedError", "network permission denied: \(target)") }
        func end(_ value: JSHostValue) -> (IPAddress, UInt16)? {
            guard let address = value["address"]?.stringValue.flatMap({ IPAddress($0) }), let port = value["port"]?.intValue.flatMap(UInt16.init(exactly:)) else { return nil }
            return (address, port)
        }
        func port(or other: UInt16? = nil) throws -> UInt16 {
            guard let port = params["port"]?.intValue.flatMap(UInt16.init(exactly:)) ?? other else { throw JSHostError.typeError("which port?") }
            return port
        }
        /// The addresses of `hostname` the rules let it reach.
        func addresses(_ use: ProgramSockets.Use, _ port: UInt16) async throws -> [IPAddress] {
            let host = params["hostname"]?.stringValue ?? "", found = try await allowed.resolve(host, for: task)
            let open = try found.filter { try allowed.allows(use, $0, port: port, for: task) }
            guard !open.isEmpty else { throw refused("\(host):\(port)") }
            return open
        }
        func with(_ more: [String: JSHostValue]) -> JSHostValue { .object((params.objectValue ?? [:]).merging(more) { $1 }) }
        switch method {
        case "connect":
            let port = try port(), found = try await addresses(.tcpConnect, port)
            return done(try await session.ask(method, with(["addresses": .array(found.map { .string($0.description) })]), data))
        case "send":
            let port = try port(), found = try await addresses(.udpSend, port)
            return done(try await session.ask(method, with(["address": .string(found[0].description)]), data))
        case "listen", "bind":
            let host = params["hostname"]?.stringValue ?? "0.0.0.0"
            guard let address = IPAddress(host == "localhost" ? "127.0.0.1" : host) else { throw JSHostError.typeError("listen on an address, not on a name") }
            let port = try port(or: 0)
            guard try allowed.allows(method == "listen" ? .tcpListen : .udpBind, address, port: port, for: task) else {
                throw JSHostError("NotAllowedError", "this plugin did not declare \(method == "listen" ? "\"tcp\" and \"listen\"" : "\"udp\"") in permissions.sockets")
            }
            return done(try await session.ask(method, ["address": .string(address.description), "port": .number(Double(port))], data))
        case "accept", "receive":
            while true {
                let answer = try await session.ask(method, params, data)
                let from = method == "accept" ? answer.0["remote"] ?? .null : answer.0
                if let (address, port) = end(from), try allowed.allows(method == "accept" ? .tcpAccept : .udpReceive, address, port: port, for: task) { return done(answer) }
                if method == "accept" { _ = try? await session.ask("close", ["socket": answer.0["socket"] ?? .null], Data()) }
            }
        case "save", "sendFile":
            let path = params["path"]?.stringValue ?? ""
            func file(_ folder: URL) throws -> URL {
                let url = try EngineFiles.url(path, in: folder.standardizedFileURL, making: method == "save")
                if method == "save" { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
                return url
            }
            let url: URL
            if let id = task ?? calls.task { url = try calls.places.use(id, file) } else if let folder { url = try file(folder) } else {
                throw JSHostError.typeError("there is no task yet, and no folder")
            }
            return done(try await session.ask(method, with(["path": .string(url.path)]), data))
        case "read", "write", "end", "close", "startTls": return done(try await session.ask(method, params, data))
        default: throw JSHostError.typeError("there is no net.\(method)")
        }
    }
}
