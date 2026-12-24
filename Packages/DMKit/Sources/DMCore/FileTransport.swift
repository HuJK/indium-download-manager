import Foundation

/// A file somebody plays, given out like a server gives it, for a program that asks for addresses (FFmpeg). Nothing
/// goes over the network, and nothing but the file is there.
public struct FileTransport: HTTPTransport {
    public static let host = "file.invalid"
    public static let address = URL(string: "http://file.invalid/file")!
    /// The rules for whoever reads it: this name and no other.
    public static let policy = NetworkPolicy(allowedHosts: [HostPattern(host)])

    /// The next bytes, nil at the end.
    public typealias Next = @Sendable () async throws -> Data?

    private let size: @Sendable () async throws -> Int64
    /// From a place on, and how far.
    private let open: @Sendable (Int64, Int64) async throws -> Next
    /// Waits while enough was read for now.
    private let pace: @Sendable () async throws -> Void

    public init(size: @escaping @Sendable () async throws -> Int64, open: @escaping @Sendable (Int64, Int64) async throws -> Next, pace: @escaping @Sendable () async throws -> Void = {}) {
        (self.size, self.open, self.pace) = (size, open, pace)
    }

    public init(_ file: ArrivingFile) {
        self.init(size: { try await file.size() }, open: { offset, end in
            let reader = file.reader(from: offset, to: end)
            return { try await reader.next() }
        })
    }

    public func paced(_ pace: @escaping @Sendable () async throws -> Void) -> FileTransport { FileTransport(size: size, open: open, pace: pace) }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard request.url == Self.address else { return HTTPResponse(url: request.url, status: 404, headers: [], body: .data(Data())) }
        let size = try await size(), range = request.value(forHeader: "Range")
        var from: Int64 = 0, end = size
        if let range, range.hasPrefix("bytes=") {
            let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            from = parts.first.flatMap { Int64($0) } ?? 0
            if parts.count > 1, let last = Int64(parts[1]) { end = min(size, last + 1) }
        }
        guard from < size, from < end else { return HTTPResponse(url: request.url, status: 416, headers: [HTTPHeader("Content-Range", "bytes */\(size)")], body: .data(Data())) }
        let next = try await open(from, end), left = Left(end - from), pace = pace
        let stream = AsyncThrowingStream<Data, Error> {
            guard left.count > 0 else { return nil }
            try await pace()
            guard let data = try await next(), !data.isEmpty else { return nil }
            return left.take(data)
        }
        return HTTPResponse(url: request.url, status: range == nil ? 200 : 206,
                            headers: [HTTPHeader("Accept-Ranges", "bytes")] + (range == nil ? [] : [HTTPHeader("Content-Range", "bytes \(from)-\(end - 1)/\(size)")]),
                            expectedLength: end - from, body: HTTPBody(stream, cancel: {}))
    }

    /// Of one answer. Only its reader touches it.
    private final class Left: @unchecked Sendable {
        var count: Int64
        init(_ count: Int64) { self.count = count }
        func take(_ data: Data) -> Data {
            let data = Int64(data.count) > count ? data.prefix(Int(count)) : data
            count -= Int64(data.count)
            return data
        }
    }
}
