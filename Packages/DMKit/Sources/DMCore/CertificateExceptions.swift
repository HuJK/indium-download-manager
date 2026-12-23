import Foundation

/// Certificates the user let a browser go on with although nobody the device trusts vouches for them
/// (a router's or a NAS's own certificate). As in Chrome: for one site and that very certificate, for
/// a week; another certificate asks again.
public struct CertificateExceptions: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public var host: String
        public var port: Int
        /// SHA-256 of the certificate (DER), in hex.
        public var fingerprint: String
        public var expires: Date
    }

    public static let lifetime: TimeInterval = 7 * 24 * 3600
    public private(set) var entries: [Entry] = []

    public init() {}

    public mutating func allow(host: String, port: Int, fingerprint: String, now: Date = Date()) {
        revoke(host: host, port: port)
        entries.removeAll { $0.expires <= now }
        entries.append(Entry(host: host.lowercased(), port: port, fingerprint: fingerprint.lowercased(), expires: now.addingTimeInterval(Self.lifetime)))
    }

    public mutating func revoke(host: String, port: Int) {
        entries.removeAll { $0.host == host.lowercased() && $0.port == port }
    }

    /// The certificate the user accepted for a site; nil when there is none, or it was a week ago.
    public func fingerprint(host: String, port: Int, now: Date = Date()) -> String? {
        entries.first { $0.host == host.lowercased() && $0.port == port && $0.expires > now }?.fingerprint
    }

    public func allows(host: String, port: Int, fingerprint: String, now: Date = Date()) -> Bool {
        self.fingerprint(host: host, port: port, now: now) == fingerprint.lowercased()
    }
}
