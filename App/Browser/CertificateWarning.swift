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
        case .untrusted where isSelfSigned: "這個網站用的是自己簽發的憑證，沒有受信任的機構證明它的身分。路由器、NAS 這類區域網路裝置常常是這樣。"
        case .untrusted: "簽發這張憑證的機構不受這台裝置信任。"
        case .expired: "這個網站的憑證已經過期。也請確認這台裝置的日期和時間正確。"
        case .notYetValid: "這個網站的憑證還沒生效。請確認這台裝置的日期和時間正確。"
        case .wrongHost: "這張憑證是給別的網站用的，不是 \(host)。"
        case .revoked: "這個網站的憑證已經被撤銷。"
        }
    }

    private var parsed: SecCertificate? { SecCertificateCreateWithData(nil, certificate as CFData) }
    var name: String { parsed.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? "（沒有名稱）" }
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
                Text("你的連線不是私人連線").font(.title2.weight(.semibold))
                Text("可能有人想從 \(Text(verbatim: problem.host).bold()) 竊取你的資訊，例如密碼、訊息或信用卡號碼。")
                if problem.changed {
                    Text("這張憑證和你之前允許的不一樣。如果你沒有重設或更新這台裝置，請不要繼續。").bold().foregroundStyle(.red)
                }
                Text(verbatim: problem.explanation).foregroundStyle(.secondary)
                Button(action: back) { Text("返回").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                Button(expanded ? "隱藏詳細資料" : "進階") { withAnimation { expanded.toggle() } }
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
                row("憑證名稱", problem.name)
                if let date = problem.validUntil { row("有效期限", date.formatted(date: .numeric, time: .omitted)) }
                row("SHA-256 指紋", Self.grouped(problem.fingerprint), mono: true)
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            if problem.canProceed {
                Text("確定這就是你要連的裝置，才繼續。這張憑證會記住 7 天；網站換了憑證會再問你。").font(.footnote).foregroundStyle(.secondary)
                Button(role: .destructive, action: proceed) {
                    Text("繼續前往 \(problem.host)（不安全）").frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            } else {
                Text(problem.reason == .revoked ? "憑證已經被撤銷，所以不能繼續前往。" : "這個網站要求一定要用安全連線，所以不能繼續前往。")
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
