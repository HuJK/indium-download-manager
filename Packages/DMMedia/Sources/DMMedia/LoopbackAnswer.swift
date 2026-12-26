import Foundation

/// What a loopback server says to the player.
struct LoopbackAnswer: Sendable {
    var status = 200
    var type = "application/octet-stream"
    var body = Data()
    /// The body of a segment that is not there yet (nil: it does not come).
    var later: (@Sendable () async -> Data?)?

    /// Sent every second until a segment is there: the system's player gives one up that is silent for a few seconds.
    /// An empty box; nobody reads it.
    static let patience = Data([0, 0, 0, 8]) + Data("free".utf8)

    /// What every path begins with; nobody else knows it.
    static func word() -> String { (0..<4).map { _ in String(UInt64.random(in: .min ... .max), radix: 36) }.joined() }
}
