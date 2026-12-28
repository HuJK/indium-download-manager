import DMCore
import Foundation
import IndiumMedia
#if os(Windows)
// (All of it has names that the app has, too.)
import var WinSDK.AF_INET
import var WinSDK.AF_INET6
import struct WinSDK.sockaddr
import struct WinSDK.sockaddr_in
import struct WinSDK.sockaddr_in6
#endif

/// `MediaCore` with the FFmpeg that is built into the app. Two of ffmpeg and one of ffprobe run at once; more wait.
public struct FFmpeg: MediaCore {
    public init() {}

    public static var version: String { String(cString: indium_media_version()) }

    /// The app was suspended, and iOS may have taken back sockets FFmpeg listens or receives UDP on: they are put
    /// back the next time FFmpeg waits for them (Packages/NativeGate).
    public static func socketsMayBeTakenBack() { indium_media_resume() }

    /// What decodes and encodes video for the Linux environment (`LinuxBackend.setVideo`).
    public static var videoDevices: UnsafeRawPointer { indium_media_video() }

    #if os(Windows) || os(Linux)
    /// The first of the program's arguments when it is only to try the video hardware; the other is for `tryVideo`.
    public static let trial = "--try-video"

    /// A graphics card's driver works inside of the app here, and may end it. So the hardware is tried in another process first, which
    /// is the program again (`trial`), and what ended the app all the same is not used again. Once, before `videoDevices` do anything.
    /// - Parameters:
    ///   - file: where that is remembered, in a folder that is there.
    ///   - about: the app's version: another one tries again.
    ///   - crashed: native code ended the app the last time, and it may have been a driver (`CrashReport.mayBeDriver`).
    public static func guardVideo(file: URL, about: String, crashed: Bool) {
        file.withUnsafeFileSystemRepresentation { indium_media_video_guard($0, about, trial, crashed ? 1 : 0) }
    }

    /// Before anything else is there. A driver's fault ends this process and nothing more.
    public static func tryVideo(_ work: String) -> Never {
        indium_media_video_trial(work)
        exit(0)
    }
    #endif

    @discardableResult
    public func run(_ job: MediaJob) async throws -> Data {
        try Task.checkCancellation()
        let run = Run(job), label = RunLabel.current ?? RunLabel("ffmpeg")
        let status = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
                // It blocks for as long as it takes.
                let thread = Thread { continuation.resume(returning: CrashRecorder.run(label) { run.start() }) }
                thread.name = "DMMedia"
                thread.start()
            }
        } onCancel: { run.stop() }
        try Task.checkCancellation()
        guard status == 0 else { throw MediaError(run.failure(status)) }
        return run.result
    }
}

/// The host of one run (indiummedia.h). Its threads call it from everywhere.
final class Run: @unchecked Sendable {
    let job: MediaJob
    private let lock = NSLock()
    private var errors: [String] = []
    /// What the firewall refused: that is why, whatever FFmpeg makes of it.
    private var refused: String?
    private var output = Data()
    private var pending = ""
    private var names: [IPAddress: String] = [:]
    /// Who was written to: their answers are let in.
    private var asked: Set<IPAddress> = []

    init(_ job: MediaJob) { self.job = job }

    var result: Data { lock.withLock { output } }

    private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    func start() -> Int32 {
        var arguments = job.arguments
        switch job.tool {
        case .ffmpeg: arguments = ["-hide_banner", "-nostats", "-progress", "indium:progress"] + arguments
        case .ffprobe: arguments = ["-hide_banner", "-o", "indium:result"] + arguments
        }
        let words = arguments.map { strdup($0)! }, folder = strdup(job.folder.standardizedFileURL.path)!
        defer { (words + [folder]).forEach { free($0) } }
        var host = indium_media_host()
        host.context = context
        host.folder = UnsafePointer(folder)
        host.log = { context, level, line in Run.of(context).log(Int(level), String(cString: line!)) }
        host.output = { context, name, data, size in
            Run.of(context).wrote(String(cString: name!), Data(bytes: data!, count: Int(size)))
        }
        host.check = { context, outbound, kind, peer, port in
            Run.of(context).check(outbound: outbound != 0, udp: kind == 17, peer!, UInt16(truncatingIfNeeded: port)) ? 1 : 0
        }
        host.allows_name = { context, name in Run.of(context).mayLookUp(String(cString: name!)) ? 1 : 0 }
        host.found = { context, name, address in
            if let address = IPAddress(address!) { Run.of(context).found(String(cString: name!), address) }
        }
        host.http_open = { context, url, headers, from in
            guard let request = Run.of(context).open(String(cString: url!), String(cString: headers!), from) else { return nil }
            return Unmanaged.passRetained(request).toOpaque()
        }
        host.http_answer = { request, wait in WebRequest.of(request).answer(milliseconds: Int(wait)) }
        host.http_read = { request, buffer, size, wait in Int32(WebRequest.of(request).read(buffer!, Int(size), milliseconds: Int(wait))) }
        host.http_close = { request in Unmanaged<WebRequest>.fromOpaque(request!).takeRetainedValue().cancel() }
        return words.map { UnsafePointer($0) as UnsafePointer<CChar>? }.withUnsafeBufferPointer { list in
            withUnsafePointer(to: host) { indium_media_run(job.tool.rawValue, Int32(list.count), list.baseAddress, $0) }
        }
    }

    func stop() { indium_media_stop(context) }

    private static func of(_ context: UnsafeMutableRawPointer?) -> Run { Unmanaged<Run>.fromOpaque(context!).takeUnretainedValue() }

    // MARK: What it says

    private func log(_ level: Int, _ line: String) {
        let isError = level <= 16
        if isError { lock.withLock { errors = errors.suffix(9) + [line] } }
        job.log?(line, isError)
    }

    /// The last of its complaints; the first ones are often about something it got over. What it says at the very end
    /// only names the file again.
    func failure(_ status: Int32) -> String {
        // Which of its parts says so is nothing to the user: "[in#0 @ 0x7c968912c0] ".
        let lines = lock.withLock { errors }.map { $0.replacingOccurrences(of: #"\[[^\]]* @ 0x[0-9a-f]+\] ?"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
        if let refused = lock.withLock({ refused }) { return refused }
        let telling = lines.filter { !$0.hasPrefix("Error opening input file") && !$0.hasPrefix("Error opening output file") }
        let text = (telling.isEmpty ? lines : telling).suffix(3).joined(separator: "\n")
        return text.isEmpty ? L("\(job.tool.rawValue) failed (\(status))") : text
    }

    private func wrote(_ name: String, _ data: Data) {
        guard name == "progress" else { return lock.withLock { output += data } }
        let block: [String: String]? = lock.withLock {
            pending += String(decoding: data, as: UTF8.self)
            // "key=value" lines; "progress=..." is the last of each block.
            guard let end = pending.range(of: "progress="), let line = pending[end.upperBound...].firstIndex(of: "\n") else { return nil }
            let lines = pending[..<end.lowerBound].split(separator: "\n")
            pending = String(pending[pending.index(after: line)...])
            return Dictionary(lines.compactMap { line in
                line.firstIndex(of: "=").map { (String(line[..<$0]), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces)) }
            }) { $1 }
        }
        guard let block, let progress = job.progress else { return }
        progress(MediaProgressReport(seconds: block["out_time_us"].flatMap(Double.init).map { max(0, $0 / 1_000_000) }, bytes: block["total_size"].flatMap { Int64($0) },
                                     speed: block["speed"].flatMap { Double($0.replacingOccurrences(of: "x", with: "")) }, frame: block["frame"].flatMap { Int($0) }))
    }

    // MARK: Where it goes

    private func check(outbound: Bool, udp: Bool, _ peer: UnsafePointer<sockaddr>, _ port: UInt16) -> Bool {
        guard let address = IPAddress(peer) else { return false }
        if !outbound, lock.withLock({ asked.contains(address) }) { return true }
        let name = lock.withLock { names[address] }
        let allowed = Firewall.shared.allows(address, port: port, transport: udp ? .udp : .tcp, direction: outbound ? .outbound : .inbound,
                                             name: outbound ? name : nil, within: job.policy)
        if outbound {
            if allowed { lock.withLock { _ = asked.insert(address) } } else { refuse(FirewallError(layer: 3, target: "\(name ?? "\(address)"):\(port)")) }
        }
        return allowed
    }

    func refuse(_ error: FirewallError) {
        lock.withLock { refused = refused ?? error.localizedDescription }
        job.log?(error.localizedDescription, true)
    }

    private func mayLookUp(_ name: String) -> Bool {
        let allowed = Firewall.shared.allows(name: name, within: job.policy) && job.policy.mayLookUp(name)
        if !allowed { refuse(FirewallError(layer: 4, target: name)) }
        return allowed
    }

    private func found(_ name: String, _ address: IPAddress) { lock.withLock { names[address] = name } }

    private func open(_ address: String, _ headers: String, _ from: Int64) -> WebRequest? {
        guard let transport = job.transport, let url = URL(string: address) else {
            log(16, job.transport == nil ? L("Addresses can't be opened here") : L("The address can't be read: \(address)"))
            return nil
        }
        var request = HTTPRequest(url: url, policy: job.policy)
        for line in headers.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            request.setHeader(line[..<colon].trimmingCharacters(in: .whitespaces), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        return WebRequest(request, from: from, transport: transport, jar: job.cookieJar) { [weak self] in self?.refuse($0) }
    }
}

private extension IPAddress {
    init?(_ address: UnsafePointer<sockaddr>) {
        let raw = UnsafeRawPointer(address)
        switch Int32(address.pointee.sa_family) {
        case AF_INET: self.init(bytes: withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in.self).sin_addr) { Array($0) })
        case AF_INET6: self.init(bytes: withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in6.self).sin6_addr) { Array($0) })
        default: return nil
        }
    }
}
