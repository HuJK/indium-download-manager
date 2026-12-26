#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import DMCore
import DMSniff
import Foundation
import Observation

/// A page whose server showed a certificate the device does not trust. The browser shows a warning in
/// its place, and the user decides (user decision 2026-12-23, as Chrome does).
struct CertificateProblem: Equatable {
    typealias Reason = WebProxyDistrust

    let url: URL
    let host: String
    let port: Int
    let certificate: Data
    let reason: Reason
    /// The site asked earlier to be reached over good HTTPS only (HSTS).
    let requiresSecure: Bool
    /// The user accepted another certificate for this site less than a week ago.
    let changed: Bool
    let facts: CertificateFacts

    /// Chrome's two cases without a way on: revoked, and HSTS.
    var canProceed: Bool { reason != .revoked && !requiresSecure }
    var fingerprint: String { CertificateStore.fingerprint(certificate) }

    var explanation: String {
        switch reason {
        case .untrusted where isSelfSigned: L("This site uses a certificate it signed itself, so no trusted authority vouches for its identity. Devices on a local network, such as routers and NAS boxes, are often like this.")
        case .untrusted: L("The authority that issued this certificate isn't trusted by this device.")
        case .expired: L("This site's certificate has expired. Also check that this device's date and time are right.")
        case .notYetValid: L("This site's certificate isn't valid yet. Check that this device's date and time are right.")
        case .wrongHost: L("This certificate is for another site, not \(host).")
        case .revoked: L("This site's certificate has been revoked.")
        }
    }

    var name: String { facts.name ?? L("(no name)") }
    var isSelfSigned: Bool { facts.isSelfSigned }
    var validUntil: Date? { facts.validUntil }

    static func == (a: Self, b: Self) -> Bool { a.url == b.url && a.certificate == b.certificate && a.reason == b.reason && a.changed == b.changed }
}

extension WebProxyDistrust {
    /// From a failed load that the web engine judged itself.
    init?(_ code: URLError.Code) {
        switch code {
        case .serverCertificateHasBadDate: self = .expired
        case .serverCertificateNotYetValid: self = .notYetValid
        case .serverCertificateUntrusted, .serverCertificateHasUnknownRoot: self = .untrusted
        default: return nil
        }
    }
}

/// The certificates the user accepted, per plugin (each has its own browser), kept with the plugin's
/// state; and the ones just refused, for the warning.
@MainActor @Observable
final class CertificateStore {
    private var accepted: [String: CertificateExceptions] = [:]
    @ObservationIgnored private var refused: [String: (certificate: Data, reason: WebProxyDistrust, at: Date)] = [:]
    @ObservationIgnored private let file: @MainActor (String) -> URL

    init(file: @escaping @MainActor (String) -> URL) { self.file = file }

    nonisolated static func fingerprint(_ certificate: Data) -> String {
        SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
    }

    private func exceptions(_ pluginID: String) -> CertificateExceptions {
        if let known = accepted[pluginID] { return known }
        return (try? Data(contentsOf: file(pluginID))).flatMap { try? JSONDecoder().decode(CertificateExceptions.self, from: $0) } ?? CertificateExceptions()
    }

    private func change(_ pluginID: String, _ body: (inout CertificateExceptions) -> Void) {
        var exceptions = exceptions(pluginID)
        body(&exceptions)
        accepted[pluginID] = exceptions
        let file = file(pluginID)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(exceptions).write(to: file, options: .atomic)
        } catch { NSLog("[certificates] cannot save: \(error)") }
    }

    /// Whether to go on with a certificate the device does not trust. What is refused is remembered a
    /// moment, for the page that fails because of it.
    func allows(_ certificate: Data, _ reason: WebProxyDistrust, host: String, port: Int, pluginID: String) -> Bool {
        if reason != .revoked,
           exceptions(pluginID).allows(host: host, port: port, fingerprint: Self.fingerprint(certificate)) { return true }
        refused = refused.filter { -$0.value.at.timeIntervalSinceNow < 60 }
        refused["\(pluginID)|\(host.lowercased()):\(port)"] = (certificate, reason, Date())
        return false
    }

    /// The same for a certificate the engine asks about itself.
    func hasAccepted(_ certificate: Data, host: String, port: Int, pluginID: String) -> Bool {
        exceptions(pluginID).allows(host: host, port: port, fingerprint: Self.fingerprint(certificate))
    }

    func lastRefused(host: String, port: Int, pluginID: String) -> (certificate: Data, reason: WebProxyDistrust)? {
        guard let found = refused["\(pluginID)|\(host.lowercased()):\(port)"], -found.at.timeIntervalSinceNow < 60 else { return nil }
        return (found.certificate, found.reason)
    }

    func accept(_ problem: CertificateProblem, pluginID: String) {
        guard problem.canProceed else { return }
        refused["\(pluginID)|\(problem.host.lowercased()):\(problem.port)"] = nil
        change(pluginID) { $0.allow(host: problem.host, port: problem.port, fingerprint: problem.fingerprint) }
    }

    /// Whether a page is on screen only because the user accepted its certificate.
    func isAccepted(_ url: URL?, pluginID: String) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host else { return false }
        // Read from memory so that the address bar follows changes.
        return (accepted[pluginID] ?? exceptions(pluginID)).fingerprint(host: host, port: url.port ?? 443) != nil
    }

    func revoke(_ url: URL, pluginID: String) {
        guard let host = url.host else { return }
        change(pluginID) { $0.revoke(host: host, port: url.port ?? 443) }
    }

    /// The plugin's website data was cleared, or the plugin removed.
    func forget(_ pluginID: String) {
        accepted[pluginID] = CertificateExceptions()
        try? FileManager.default.removeItem(at: file(pluginID))
    }
}
