import CryptoKit
import DMCore
import Foundation
import Security
import SwiftUI

/// A page whose server showed a certificate the device does not trust. The browser shows a warning in
/// its place, and the user decides (user decision 2026-12-23, as Chrome does).
struct CertificateProblem: Equatable {
    enum Reason: Equatable {
        /// Nobody the device trusts vouches for it; often made by the device itself.
        case untrusted
        case expired, notYetValid, wrongHost, revoked

        /// From a trust evaluation (`SecTrustEvaluateWithError`).
        init(trustError: Int) {
            switch OSStatus(truncatingIfNeeded: trustError) {
            case errSecCertificateExpired: self = .expired
            case errSecCertificateNotValidYet: self = .notYetValid
            case errSecHostNameMismatch: self = .wrongHost
            case errSecCertificateRevoked: self = .revoked
            default: self = .untrusted
            }
        }

        /// From a failed load that WebKit judged itself.
        init?(urlError: Int) {
            switch urlError {
            case NSURLErrorServerCertificateHasBadDate: self = .expired
            case NSURLErrorServerCertificateNotYetValid: self = .notYetValid
            case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot: self = .untrusted
            default: return nil
            }
        }
    }

    let url: URL
    let host: String
    let port: Int
    let certificate: Data
    let reason: Reason
    /// The site asked earlier to be reached over good HTTPS only (HSTS).
    let requiresSecure: Bool
    /// The user accepted another certificate for this site less than a week ago.
    let changed: Bool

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

    private var parsed: SecCertificate? { SecCertificateCreateWithData(nil, certificate as CFData) }
    var name: String { parsed.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? L("(no name)") }
    var isSelfSigned: Bool {
        guard let parsed, let issuer = SecCertificateCopyNormalizedIssuerSequence(parsed), let subject = SecCertificateCopyNormalizedSubjectSequence(parsed) else { return false }
        return issuer as Data == subject as Data
    }
    var validUntil: Date? {
        guard #available(iOS 18.0, *), let parsed else { return nil }
        return SecCertificateCopyNotValidAfterDate(parsed) as Date?
    }
}

/// The certificates the user accepted, per plugin (each has its own browser), kept with the plugin's
/// state; and the ones just refused, for the warning.
@MainActor @Observable
final class CertificateStore {
    private var accepted: [String: CertificateExceptions] = [:]
    @ObservationIgnored private var refused: [String: (certificate: Data, error: Int, at: Date)] = [:]
    @ObservationIgnored private let file: @MainActor (String) -> URL

    init(file: @escaping @MainActor (String) -> URL) { self.file = file }

    nonisolated static func fingerprint(_ certificate: Data) -> String {
        SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func leaf(_ trust: SecTrust) -> Data? {
        (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first.map { SecCertificateCopyData($0) as Data }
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
    func allows(_ certificate: Data, error: Int, host: String, port: Int, pluginID: String) -> Bool {
        if CertificateProblem.Reason(trustError: error) != .revoked,
           exceptions(pluginID).allows(host: host, port: port, fingerprint: Self.fingerprint(certificate)) { return true }
        refused = refused.filter { -$0.value.at.timeIntervalSinceNow < 60 }
        refused["\(pluginID)|\(host.lowercased()):\(port)"] = (certificate, error, Date())
        return false
    }

    /// The same for a certificate WebKit asks about itself.
    func hasAccepted(_ certificate: Data, host: String, port: Int, pluginID: String) -> Bool {
        exceptions(pluginID).allows(host: host, port: port, fingerprint: Self.fingerprint(certificate))
    }

    func lastRefused(host: String, port: Int, pluginID: String) -> (certificate: Data, error: Int)? {
        guard let found = refused["\(pluginID)|\(host.lowercased()):\(port)"], -found.at.timeIntervalSinceNow < 60 else { return nil }
        return (found.certificate, found.error)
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

struct CertificateWarningView: View {
    let problem: CertificateProblem
    let back: () -> Void
    let proceed: () -> Void
    @State private var expanded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 44)).foregroundStyle(.red)
                Text("Your Connection Isn't Private").font(.title2.weight(.semibold))
                Text("Someone may be trying to steal your information from \(Text(verbatim: problem.host).bold()), such as passwords, messages or credit card numbers.")
                if problem.changed {
                    Text("This certificate isn't the one you allowed before. If you haven't reset or updated this device, don't continue.").bold().foregroundStyle(.red)
                }
                Text(verbatim: problem.explanation).foregroundStyle(.secondary)
                Button(action: back) { Text("Go Back").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                Button(expanded ? "Hide Details" : "Advanced") { withAnimation { expanded.toggle() } }
                    .frame(maxWidth: .infinity)
                if expanded { details }
            }
            .padding(24)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .safeAreaPadding(.bottom, BrowserBar.height)
        .background(Color(.systemBackground))
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                row(L("Certificate Name"), problem.name)
                if let date = problem.validUntil { row(L("Valid Until"), date.formatted(date: .numeric, time: .omitted)) }
                row(L("SHA-256 Fingerprint"), Self.grouped(problem.fingerprint), mono: true)
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            if problem.canProceed {
                Text("Continue only if you're sure this is the device you want to reach. The certificate is remembered for 7 days; if the site changes it, you'll be asked again.").font(.footnote).foregroundStyle(.secondary)
                Button(role: .destructive, action: proceed) {
                    Text("Continue to \(problem.host) (not secure)").frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            } else {
                Text(problem.reason == .revoked ? "The certificate has been revoked, so you can't continue." : "This site requires a secure connection, so you can't continue.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ title: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(mono ? .caption.monospaced() : .callout).textSelection(.enabled)
        }
    }

    private static func grouped(_ hex: String) -> String {
        let letters = Array(hex.uppercased())
        return stride(from: 0, to: letters.count, by: 2).map { String(letters[$0..<min($0 + 2, letters.count)]) }.joined(separator: " ")
    }
}
